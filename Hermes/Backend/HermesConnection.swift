import Foundation

/// A failure with the words the user should read.
struct HermesFailure: Error {
    var message: String
    static func failure(_ message: String) -> HermesFailure { HermesFailure(message: message) }
}

/// Limits apply to actual delivered bytes, even without Content-Length or
/// when the transport decompresses the response. No partial body is returned.
enum HermesResponseBudget {
    static let control = 256 * 1024
    static let dashboard = 4 * 1024 * 1024
    static let ordinary = 16 * 1024 * 1024
    static let attachment = 24_000_000

    enum LimitError: Error, Equatable { case tooLarge }

    static func limit(for path: String) -> Int {
        switch path {
        case "api/status", "api/auth/me", "api/auth/ws-ticket", "auth/password-login":
            return control
        case "api/coco/device-enroll":
            return 4096
        case "api/fs/read-data-url":
            return attachment
        default:
            return ordinary
        }
    }

    static func collect<S: AsyncSequence>(_ bytes: S, expectedLength: Int64, limit: Int) async throws -> Data
        where S.Element == UInt8 {
        guard limit >= 0, expectedLength <= Int64(limit) else { throw LimitError.tooLarge }
        try Task.checkCancellation()
        var result = Data()
        if expectedLength > 0 { result.reserveCapacity(min(Int(expectedLength), 64 * 1024)) }
        for try await byte in bytes {
            guard result.count < limit else { throw LimitError.tooLarge }
            result.append(byte)
            if result.count % (16 * 1024) == 0 { try Task.checkCancellation() }
        }
        try Task.checkCancellation()
        return result
    }

    @concurrent
    static func receive(_ request: URLRequest, using session: URLSession, limit: Int) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        var finished = false
        defer { if !finished { bytes.task.cancel() } }
        let data = try await collect(bytes, expectedLength: response.expectedContentLength, limit: limit)
        finished = true
        return (data, response)
    }
}

/// Never forward authentication bodies, tokens or tickets to another origin
/// (including HTTPS-to-HTTP redirects). Same-origin redirects are permitted
/// except for the exact, state-changing enrollment endpoint.
final class HermesOriginRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func scheme(_ u: URL) -> String? { u.scheme?.lowercased() }
        func port(_ u: URL) -> Int? {
            u.port ?? (scheme(u) == "https" || scheme(u) == "wss" ? 443 : 80)
        }
        guard let sa = scheme(a), ["http", "https", "ws", "wss"].contains(sa),
              let ah = a.host?.lowercased(), let bh = b.host?.lowercased() else { return false }
        return sa == scheme(b) && ah == bh && port(a) == port(b)
            && b.user == nil && b.password == nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let destination = request.url,
              original.path != "/api/coco/device-enroll",
              Self.sameOrigin(original, destination) else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// The connection to the one Hermes dashboard: its saved
/// record, its sign-in, and the session everything else
/// rides on. Follows Hermex's connection discipline (MIT,
/// adapted): the dashboard's public status is read before
/// any password moves; the host's install identity is
/// learned on first sight and checked on every later
/// sign-in, so a password is never sent to a changed host;
/// authorisation is the dashboard's own session cookie in
/// an ephemeral session (or, for an open loopback dashboard,
/// its page token, held in memory only); a 401 earns one
/// shared re-sign-in and exactly one resend.
@MainActor
final class HermesConnection: ObservableObject {
    enum State: Equatable {
        case notConfigured
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    @Published private(set) var state: State
    @Published private(set) var server: StoredHermesServer?

    private var session: URLSession
    private var socketSession: URLSession
    private var pageToken: String?
    private var signInTask: (id: UUID, task: Task<Void, Error>)?
    private var heartbeat: Task<Void, Never>?
    private let offlineFixture: Bool
    private(set) var authenticationGeneration = UUID()
    private(set) var manuallyDisconnected = false
    /// Advances on every installation switch and profile switch so stale
    /// sockets, events and replies cannot touch the selected scope.
    let identityFence = GenerationFence()
    /// Saved installations on this iPhone. The active one mirrors `server`.
    let installations: InstallationStore
    private(set) var migrationReport: InstallationMigrationReport?

    /// Use a separate long-lived ephemeral session for WebSockets. The
    /// short REST resource timeout must not become a socket lifetime limit.
    var webSocketSession: URLSession { socketSession }

    private static func makeSocketSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: configuration, delegate: HermesOriginRedirectGuard(), delegateQueue: nil)
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: HermesOriginRedirectGuard(), delegateQueue: nil)
    }

    /// Only the dashboard owns its sign-in. No auth material is returned to the reader.
    func personalizationRead(_ url: URL, scope: CocoSettingsScope, headers: [(String, String)],
                             body: Data, delegate: PersonalizationURLSessionTransport) async throws -> (Data, HTTPURLResponse) {
        guard scope.isCurrent(self), pageToken == nil, !offlineFixture,
              let server, let install = server.installID, !install.isEmpty,
              PersonalizationSignature.permitsRead(url, on: server.baseURL) else {
            throw PersonalizationWireError.notEnrolled
        }
        let generation = authenticationGeneration
        // Personalization rides the dashboard's own session cookie. A read
        // without a signed-in session fails authorization at the host, so it
        // is never shown as a transport failure worth retrying blindly.
        if state != .connected {
            do { try await relogin(stored: server, generation: generation) }
            catch is CancellationError { throw CancellationError() }
            catch let error as URLError { throw error }
            catch { throw PersonalizationWireError.host(code: "unauthenticated", retryAfter: nil) }
            guard scope.isCurrent(self) else { throw CancellationError() }
            // The sign-in succeeded: the session is live, so further reads
            // do not re-run the whole sign-in.
            state = .connected
        }
        do {
            let (data, response) = try await performPersonalizationRead(url, scope: scope,
                                                                        headers: headers, body: body, delegate: delegate)
            guard let http = response as? HTTPURLResponse, http.url == url else {
                throw PersonalizationWireError.transport
            }
            guard http.statusCode != 401 else {
                // One shared re-sign-in and exactly one resend, like signedRequest.
                do { try await relogin(stored: server, generation: generation) }
                catch is CancellationError { throw CancellationError() }
                catch let error as URLError { throw error }
                catch { throw PersonalizationWireError.host(code: "unauthenticated", retryAfter: nil) }
                guard scope.isCurrent(self) else { throw CancellationError() }
                let (retriedData, retriedResponse) = try await performPersonalizationRead(
                    url, scope: scope, headers: headers, body: body, delegate: delegate)
                guard let retriedHTTP = retriedResponse as? HTTPURLResponse, retriedHTTP.url == url else {
                    throw PersonalizationWireError.transport
                }
                return (retriedData, retriedHTTP)
            }
            return (data, http)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PersonalizationWireError {
            throw error
        } catch {
            throw PersonalizationWireError.transport
        }
    }

    private func performPersonalizationRead(_ url: URL, scope: CocoSettingsScope, headers: [(String, String)],
                                            body: Data, delegate: PersonalizationURLSessionTransport) async throws -> (Data, URLResponse) {
        guard let jar = session.configuration.httpCookieStorage else {
            throw PersonalizationWireError.notEnrolled
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = jar
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        let reader = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { reader.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        for (name, value) in try PersonalizationSignature.outboundHeaders(headers) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = body
        let (data, response) = try await HermesResponseBudget.receive(request, using: reader,
                                                                      limit: PersonalizationWire.maxPageBytes)
        guard scope.isCurrent(self) else { throw CancellationError() }
        return (data, response)
    }

    private func invalidateAuthentication() {
        authenticationGeneration = UUID()
        signInTask?.task.cancel()
        signInTask = nil
        pageToken = nil
        session.invalidateAndCancel()
        socketSession.invalidateAndCancel()
        session = Self.makeSession()
        socketSession = Self.makeSocketSession()
    }

    private func sameScope(_ stored: StoredHermesServer) -> Bool {
        guard let current = server else { return false }
        return current.address == stored.address && current.username == stored.username
            && current.password == stored.password && current.profileName == stored.profileName
    }

    private func requireCurrent(_ generation: UUID, stored: StoredHermesServer? = nil) throws {
        guard generation == authenticationGeneration, !Task.isCancelled,
              stored.map(sameScope) ?? true else { throw CancellationError() }
    }

    static func identityChanged(from old: StoredHermesServer?, to new: StoredHermesServer?) -> Bool {
        guard let old, let new else { return (old == nil) != (new == nil) }
        return old.address != new.address || old.username != new.username
            || old.installID != new.installID
    }

    private static let storageKey = "hermes.server"

    init(loadSavedServer: Bool = true, installationVault: InstallationVault? = nil,
         offlineFixture: Bool = false) {
        self.offlineFixture = offlineFixture
        session = Self.makeSession()
        socketSession = Self.makeSocketSession()
        // Fixtures and tests never touch the real Keychain registry.
        if offlineFixture {
            installations = InstallationStore(vault: InMemoryInstallationVault())
        } else {
            installations = InstallationStore(vault: installationVault
                ?? (loadSavedServer ? KeychainInstallationVault() : InMemoryInstallationVault()))
        }

        if !offlineFixture, loadSavedServer, let text = Keychain.string(forKey: Self.storageKey),
           let data = text.data(using: .utf8),
           let stored = try? JSONDecoder().decode(StoredHermesServer.self, from: data) {
            server = stored
            state = .disconnected
        } else {
            state = .notConfigured
        }
        if !offlineFixture, loadSavedServer {
            // Idempotent and non-destructive: the legacy record stays in place.
            migrationReport = InstallationMigration.migrate(legacy: server, into: installations)
        }
        advanceIdentityFence()
        if !offlineFixture { startHeartbeat() }
    }

    private func advanceIdentityFence() {
        identityFence.advance(installation: InstallationID(server?.installID), profile: currentProfile)
    }

    // MARK: - The saved server

    /// Saves the form's values. The host identity survives an
    /// edit only when the address is unchanged, as in Hermex.
    func save(address rawAddress: String, username: String, password: String) throws {
        guard !offlineFixture else { throw HermesFailure.failure("Offline fixture cannot save credentials.") }
        let url = try HermesAddress.parse(rawAddress)
        let normalizedUsername = username.trimmingCharacters(in: .whitespaces)
        let sameAddress = server?.address == url.absoluteString
        let sameAccount = sameAddress && server?.username == normalizedUsername
        let changedAccount = sameAddress && !sameAccount
        if changedAccount, let old = server {
            let records = try ConversationCache.shared.outgoingIndex()
            guard !records.contains(where: { $0.target.server == old.address && $0.delivery.isPending }) else {
                throw HermesFailure.failure("Review pending messages or explicitly remove the old server before changing its account.")
            }
        }
        let record = StoredHermesServer(
            address: url.absoluteString,
            username: normalizedUsername,
            password: password,
            installID: sameAddress ? server?.installID : nil,
            version: sameAddress ? server?.version : nil,
            profile: sameAccount ? server?.profile : nil)
        // Purge an old account's cache before publishing its replacement to
        // Keychain. A crash between those operations cannot relabel old data.
        if changedAccount, let old = server {
            do {
                try FeedDisk.shared.removeServer(old.address)
                try IdeaDisk.shared.removeServer(old.address)
                try GoalDisk.shared.removeServer(old.address)
            } catch { throw HermesFailure.failure("Could not clear the previous account's personalization data. Unlock the device and try again.") }
            ConversationCache.shared.removeAll(server: old.address)
            HermesChat.forgetRememberedSessions(server: old.address)
            // The replaced account's saved installation goes with its data.
            if let previous = installations.record(matching: old) {
                _ = try? installations.unlink(previous.id, pendingCount: 0, removeLocalData: true)
            }
        }
        guard persist(record) else { throw HermesFailure.failure("Could not save credentials in Keychain.") }
        invalidateAuthentication()
        manuallyDisconnected = false
        server = record
        installations.upsertActive(record)
        advanceIdentityFence()
        state = .disconnected
    }

    /// The profile every call is scoped to.
    var currentProfile: String { server?.profileName ?? "default" }

    /// Points the whole app at another profile on the
    /// host. Callers follow with a chat re-attach; the
    /// data stores notice the change and reload.
    @discardableResult
    func setProfile(_ name: String) -> Bool {
        guard !offlineFixture else { return false }
        guard var record = server else { return false }
        if record.profileName == name { return true }
        record.profile = name
        guard persist(record) else { return false }
        // Preserve the authenticated cookie jar, but fence all old-profile
        // REST replies and any pending sign-in before publishing the profile.
        authenticationGeneration = UUID()
        signInTask?.task.cancel()
        signInTask = nil
        server = record
        installations.upsertActive(record)
        advanceIdentityFence()
        return true
    }

    @discardableResult
    func removeServer() -> Bool {
        guard !offlineFixture else { return false }
        // Do not report removal as successful while personal feed files remain.
        if let address = server?.address {
            do {
                try FeedDisk.shared.removeServer(address)
                try IdeaDisk.shared.removeServer(address)
                try GoalDisk.shared.removeServer(address)
            } catch { disconnect(); return false }
        }
        guard Keychain.set(nil, forKey: Self.storageKey) else {
            disconnect()
            return false
        }
        if let address = server?.address {
            ConversationCache.shared.removeAll(server: address)
            HermesChat.forgetRememberedSessions(server: address)
        }
        // Local only: forget this iPhone's saved installation. Nothing on the
        // host is deleted.
        if let old = server, let record = installations.record(matching: old) {
            _ = try? installations.unlink(record.id, pendingCount: 0, removeLocalData: true)
        }
        invalidateAuthentication()
        manuallyDisconnected = true
        server = nil
        advanceIdentityFence()
        state = .notConfigured
        return true
    }

    /// Coming back to the app: whatever the heartbeat has
    /// not caught up with yet is retried right away, so the
    /// header never sits on a stale "disconnected" while
    /// the Mac is in fact reachable.
    func resumeIfNeeded() async {
        guard !offlineFixture, server != nil, !manuallyDisconnected else { return }
        switch state {
        case .disconnected, .failed:
            await connect()
        case .connected:
            let generation = authenticationGeneration
            if let stored = server, (try? await probe(base: stored.baseURL)) == nil,
               generation == authenticationGeneration, !manuallyDisconnected {
                state = .disconnected
                await connect()
            }
        case .notConfigured, .connecting:
            break
        }
    }

    func disconnect() {
        manuallyDisconnected = true
        invalidateAuthentication()
        if server != nil { state = .disconnected }
    }

    private func persist(_ record: StoredHermesServer) -> Bool {
        guard !offlineFixture, let data = try? JSONEncoder().encode(record), let value = String(data: data, encoding: .utf8) else { return false }
        return Keychain.set(value, forKey: Self.storageKey)
    }

#if DEBUG
    /// No credentials, disk changes or real network requests in outbox fixtures.
    func configureForOutboxTest(_ record: StoredHermesServer, connected: Bool) {
        server = record
        authenticationGeneration = UUID()
        manuallyDisconnected = false
        state = connected ? .connected : .disconnected
    }
#endif

    // MARK: - Connecting

    func connect() async {
        guard !offlineFixture, var stored = server, state != .connecting else { return }
        manuallyDisconnected = false
        invalidateAuthentication()
        let generation = authenticationGeneration
        state = .connecting
        do {
            guard HermesAddress.isAllowedTransport(stored.baseURL) else {
                throw HermesFailure.failure("Use HTTPS, or explicitly configure HTTP on a trusted local network.")
            }
            let status = try await probe(base: stored.baseURL)
            try requireCurrent(generation, stored: stored)
            try checkGate(status: status, stored: stored)
            if stored.installID == nil { stored.installID = status.installID }
            try await performSignIn(status: status, stored: stored, generation: generation)
            try requireCurrent(generation, stored: stored)
            if stored.installID == nil, let after = try? await probe(base: stored.baseURL) {
                try requireCurrent(generation, stored: stored)
                stored.installID = after.installID
            }
            try requireCurrent(generation, stored: stored)
            stored.version = status.version ?? stored.version
            guard persist(stored) else { throw HermesFailure.failure("Could not save the verified host identity in Keychain.") }
            let learnedIdentity = server?.installID != stored.installID
            server = stored
            if let record = installations.upsertActive(stored) {
                try? installations.recordStatus(record.id, status: status)
                try? installations.recordSignedIn(record.id)
            }
            if learnedIdentity { advanceIdentityFence() }
            state = .connected
        } catch {
            guard generation == authenticationGeneration, sameScope(stored), !Task.isCancelled else { return }
            recordConnectFailure(error, stored: stored)
            // Discard any partial sign-in cookie or token from this attempt.
            invalidateAuthentication()
            if let failure = error as? HermesFailure { state = .failed(failure.message) }
            else { state = .disconnected }
        }
    }

    /// The version gate and the identity check — both run
    /// before the password is sent, in that order.
    private func checkGate(status: HermesStatus, stored: StoredHermesServer) throws {
        if let version = status.version, !HermesVersion.isSupported(version) {
            throw HermesFailure.failure("This Hermes is version \(version). Hermes 0.21.3 or newer is needed.")
        }
        if let saved = stored.installID, status.installID != saved {
            throw HermesFailure.failure("Hermes could not prove the saved installation identity. Verify the server before reconnecting.")
        }
        guard status.authRequired != nil else {
            throw HermesFailure.failure("This dashboard does not say how it signs in, so it is not supported.")
        }
    }

    private func performSignIn(status: HermesStatus, stored: StoredHermesServer, generation: UUID) async throws {
        try requireCurrent(generation, stored: stored)
        if status.authRequired == false {
            try await openSignIn(stored: stored, generation: generation)
            return
        }
        guard status.authProviders.contains("basic") else {
            throw HermesFailure.failure("This Hermes signs in through a browser, which is not supported yet.")
        }
        guard !stored.username.isEmpty || !stored.password.isEmpty else {
            throw HermesFailure.failure("Add the dashboard's username and password first.")
        }
        try await passwordSignIn(stored: stored, generation: generation)
    }

    private func passwordSignIn(stored: StoredHermesServer, generation: UUID) async throws {
        var request = URLRequest(url: stored.baseURL.appendingPathComponent("auth/password-login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "provider": "basic", "username": stored.username, "password": stored.password,
        ])
        let (_, response) = try await HermesResponseBudget.receive(request, using: session, limit: HermesResponseBudget.control)
        try requireCurrent(generation, stored: stored)
        guard let http = response as? HTTPURLResponse else {
            throw HermesFailure.failure("The dashboard did not answer.")
        }
        guard http.statusCode == 200 else {
            throw HermesFailure.failure(http.statusCode == 401 || http.statusCode == 403
                ? "The dashboard refused that username and password."
                : "Sign-in was refused (\(http.statusCode)).")
        }
        // Identity proof: the session must be the basic user.
        let (data, meResponse) = try await signedRequest(path: "api/auth/me", stored: stored, allowRelogin: false)
        try requireCurrent(generation, stored: stored)
        guard (meResponse as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["provider"] as? String == "basic" else {
            throw HermesFailure.failure("The dashboard signed in a different identity than expected.")
        }
    }

    /// An open loopback dashboard: its page carries a session
    /// token, held in memory only and sent as its own header.
    private func openSignIn(stored: StoredHermesServer, generation: UUID) async throws {
        let base = stored.baseURL
        let (data, _) = try await HermesResponseBudget.receive(URLRequest(url: base), using: session, limit: HermesResponseBudget.dashboard)
        try requireCurrent(generation, stored: stored)
        let page = String(data: data, encoding: .utf8) ?? ""
        guard let token = Self.pageToken(in: page) else {
            throw HermesFailure.failure("This dashboard is open but gave no session token.")
        }
        var proof = URLRequest(url: base.appendingPathComponent("api/profiles/active"))
        proof.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
        let (_, response) = try await HermesResponseBudget.receive(proof, using: session, limit: HermesResponseBudget.control)
        try requireCurrent(generation, stored: stored)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw HermesFailure.failure("The dashboard's session token was refused.")
        }
        pageToken = token
    }

    private static func pageToken(in page: String) -> String? {
        let pattern = #"__HERMES_SESSION_TOKEN__\s*=\s*"([^"\\]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: page, range: NSRange(page.startIndex..., in: page)),
              let range = Range(match.range(at: 1), in: page) else { return nil }
        return String(page[range])
    }

    /// The dashboard's public status. Cookies stay off for
    /// this one read, as in Hermex.
    func probe(base: URL) async throws -> HermesStatus {
        guard !offlineFixture else { throw HermesFailure.failure("Offline fixture cannot probe a host.") }
        guard HermesAddress.isAllowedTransport(base) else { throw HermesFailure.failure("Unsafe server transport.") }
        let generation = authenticationGeneration
        var request = URLRequest(url: base.appendingPathComponent("api/status"))
        request.httpShouldHandleCookies = false
        let (data, response) = try await HermesResponseBudget.receive(request, using: session, limit: HermesResponseBudget.control)
        try requireCurrent(generation)
        guard let http = response as? HTTPURLResponse else {
            throw HermesFailure.failure("The dashboard did not answer.")
        }
        if http.statusCode == 400,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let detail = object["detail"] as? String, detail.hasPrefix("Invalid Host header") {
            throw HermesFailure.failure("The dashboard refused this address. Its public URL setting probably names a different one.")
        }
        guard http.statusCode == 200 else {
            throw HermesFailure.failure(http.statusCode == 404 || http.statusCode == 401
                ? "That address is not a Hermes dashboard."
                : "The dashboard answered \(http.statusCode).")
        }
        do {
            return try JSONDecoder().decode(HermesStatus.self, from: data)
        } catch {
            throw HermesFailure.failure("That address is not a Hermes dashboard.")
        }
    }

    // MARK: - Signed-in requests

    /// One signed-in request against the dashboard. A 401
    /// earns one shared re-sign-in and exactly one resend —
    /// safe because the host's auth gate runs before its
    /// handlers, so the first attempt cannot have executed.
    /// Asks the host to restart its gateway — the force
    /// path its own dashboard uses, which does not wait
    /// for live sessions to finish. The connection drops
    /// and recovers on its own afterwards.
    func restartGateway() async throws {
        // The default profile's gateway is what the host restarts when unasked.
        let query = currentProfile == "default" ? [] : [URLQueryItem(name: "profile", value: currentProfile)]
        let (_, response) = try await signedRequest(path: "api/gateway/restart", method: "POST", query: query)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw HermesFailure.failure("Hermes refused the restart.")
        }
    }

    func signedRequest(path: String, method: String = "GET", json: Any? = nil,
                       query: [URLQueryItem] = [],
                       stored override: StoredHermesServer? = nil,
                       allowRelogin: Bool = true) async throws -> (Data, URLResponse) {
        guard !offlineFixture else { throw HermesFailure.failure("Offline fixture cannot make host requests.") }
        guard let stored = override ?? server else {
            throw HermesFailure.failure("No server is saved.")
        }
        let generation = authenticationGeneration
        try requireCurrent(generation, stored: stored)
        guard !manuallyDisconnected, HermesAddress.isAllowedTransport(stored.baseURL) else {
            throw HermesFailure.failure("The server is disconnected or its transport is unsafe.")
        }
        let first: (Data, URLResponse)
        do { first = try await rawRequest(path: path, method: method, json: json, query: query, stored: stored) }
        catch {
            #if DEBUG
            DebugConnectionTrace.http(path: path, status: 0, data: nil, error: error)
            #endif
            throw error
        }
        #if DEBUG
        DebugConnectionTrace.http(path: path, status: (first.1 as? HTTPURLResponse)?.statusCode ?? 0, data: first.0)
        #endif
        try requireCurrent(generation, stored: stored)
        let (data, response) = first
        guard allowRelogin, (response as? HTTPURLResponse)?.statusCode == 401 else {
            return (data, response)
        }
        try await relogin(stored: stored, generation: generation)
        try requireCurrent(generation, stored: stored)
        let second = try await rawRequest(path: path, method: method, json: json, query: query, stored: stored)
        try requireCurrent(generation, stored: stored)
        #if DEBUG
        DebugConnectionTrace.http(path: path + " (after sign-in)", status: (second.1 as? HTTPURLResponse)?.statusCode ?? 0, data: second.0)
        #endif
        return second
    }

    private func rawRequest(path: String, method: String, json: Any?, query: [URLQueryItem], stored: StoredHermesServer) async throws -> (Data, URLResponse) {
        var url = stored.baseURL
        for component in path.split(separator: "/") { url.appendPathComponent(String(component)) }
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = query
            if let withQuery = components.url { url = withQuery }
        }
        var request = URLRequest(url: url)
        // A preview revalidation must reach the host rather than return an
        // earlier successful body after the underlying file was deleted.
        if path == "api/fs/read-data-url" || path == "api/fs/download" {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        request.httpMethod = method
        if let pageToken { request.setValue(pageToken, forHTTPHeaderField: "X-Hermes-Session-Token") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return try await HermesResponseBudget.receive(request, using: session, limit: HermesResponseBudget.limit(for: path))
    }

    /// Single-flight: everyone who hits a 401 shares the one
    /// re-sign-in already running.
    private func relogin(stored: StoredHermesServer, generation: UUID) async throws {
        try requireCurrent(generation, stored: stored)
        if let signInTask {
            try await signInTask.task.value
            try requireCurrent(generation, stored: stored)
            return
        }
        let id = UUID()
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let status = try await self.probe(base: stored.baseURL)
            try self.requireCurrent(generation, stored: stored)
            try self.checkGate(status: status, stored: stored)
            try await self.performSignIn(status: status, stored: stored, generation: generation)
        }
        signInTask = (id, task)
        defer { if signInTask?.id == id { signInTask = nil } }
        try await task.value
        try requireCurrent(generation, stored: stored)
    }

    /// The open-mode page token, when this connection
    /// signed in with one: the gateway socket presents it
    /// as a query item instead of a ticket.
    var openToken: String? { pageToken }

    /// A single-use ticket for the gateway socket, minted
    /// inside the connection so the 401 rule applies.
    func wsTicket() async throws -> String {
        let (data, response) = try await signedRequest(path: "api/auth/ws-ticket", method: "POST", json: [String: String]())
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ticket = object["ticket"] as? String, !ticket.isEmpty else {
            throw HermesFailure.failure("The dashboard refused a gateway ticket.")
        }
        return ticket
    }

    // MARK: - Reachability

    /// While a server is saved, a slow heartbeat keeps the
    /// presence honest: a dashboard that goes away shows as
    /// disconnected, and one that comes back re-signs-in on
    /// its own.
    private func startHeartbeat() {
        heartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.server != nil, !self.manuallyDisconnected else { continue }
                switch self.state {
                case .connected:
                    let generation = self.authenticationGeneration
                    if let stored = self.server, (try? await self.probe(base: stored.baseURL)) == nil,
                       generation == self.authenticationGeneration, !self.manuallyDisconnected {
                        self.invalidateAuthentication()
                        self.state = .disconnected
                    }
                case .disconnected:
                    await self.connect()
                case .notConfigured, .connecting, .failed:
                    continue
                }
            }
        }
    }
}

// MARK: - Multiple installations

extension HermesConnection: FleetTransport {
    /// The saved installation the app is pointed at.
    var activeInstallation: InstallationRecord? { server.flatMap(installations.record(matching:)) }

    /// Points the app at another saved installation. Nothing moves between
    /// installations: owner-scoped caches, outbox and approvals stay with the
    /// owner that created them, and the fence drops anything still in flight.
    func selectInstallation(_ id: UUID) throws {
        let next = try installations.select(id)
        if let server, installations.record(matching: server)?.id == id, server == next { return }
        guard persist(next) else { throw HermesFailure.failure("Could not save credentials in Keychain.") }
        invalidateAuthentication()
        manuallyDisconnected = false
        server = next
        advanceIdentityFence()
        state = .disconnected
    }

    /// Saves another installation without switching to it.
    @discardableResult
    func addInstallation(address: String, username: String, password: String,
                         kind: InstallationKind?, label: String?) throws -> InstallationRecord {
        do {
            return try installations.add(address: address, username: username, password: password,
                                         kind: kind, label: label)
        } catch let error as InstallationStoreError {
            throw HermesFailure.failure(error.message)
        }
    }

    /// Local disconnect: keeps credentials and data, stops reconnecting.
    func disconnectInstallation(_ id: UUID) {
        try? installations.disconnect(id)
        if activeInstallation?.id == id { disconnect() }
    }

    func reconnectInstallation(_ id: UUID) async {
        try? installations.reconnect(id)
        if activeInstallation?.id == id {
            await connect()
        } else {
            try? selectInstallation(id)
            await connect()
        }
    }

    /// Pending outbox entries owned by a saved installation (read only).
    func pendingCount(for record: InstallationRecord) -> Int {
        guard !offlineFixture else { return 0 }
        guard let index = try? ConversationCache.shared.outgoingIndex() else { return 0 }
        return index.filter {
            $0.delivery.isPending && $0.target.server == record.address && $0.target.username == record.username
                && ($0.target.installID == nil || record.installID == nil || $0.target.installID == record.installID)
        }.count
    }

    /// Unlinks a saved installation from this iPhone. Never contacts the host
    /// and never deletes a remote profile. The active installation goes
    /// through `removeServer`, which also clears its local caches.
    @discardableResult
    func unlinkInstallation(_ id: UUID, removeLocalData: Bool) throws -> InstallationUnlinkReceipt {
        guard let record = installations.record(id) else { throw HermesFailure.failure(InstallationStoreError.notFound.message) }
        let pending = pendingCount(for: record)
        if pending > 0 && !removeLocalData {
            throw HermesFailure.failure(InstallationStoreError.pendingWork(pending).message)
        }
        if activeInstallation?.id == id {
            guard removeServer() else { throw HermesFailure.failure("Could not remove saved credentials. Hermes has been disconnected.") }
            return InstallationUnlinkReceipt(recordID: id, hostLabel: record.hostLabel, remoteMutations: 0)
        }
        do {
            return try installations.unlink(id, pendingCount: pending, removeLocalData: removeLocalData)
        } catch let error as InstallationStoreError {
            throw HermesFailure.failure(error.message)
        }
    }

    func diagnostics(for record: InstallationRecord) -> ConnectionDiagnostics {
        ConnectionDiagnostics(record: record)
    }

    fileprivate func recordConnectFailure(_ error: Error, stored: StoredHermesServer) {
        guard let record = installations.record(matching: stored) else { return }
        let message = (error as? HermesFailure)?.message
        if error is URLError || message == "The dashboard did not answer." {
            try? installations.recordUnreachable(record.id, message: message ?? "The host did not answer.")
        } else if let message, message.contains("refused that username") || message.contains("token was refused")
                    || message.contains("different identity") {
            try? installations.recordAuthFailure(record.id, message: message)
        } else if let message, message.contains("installation identity") {
            try? installations.update(record.id) { $0.compatibility = .identityMismatch; $0.lastFailure = message }
        } else if let message, message.contains("or newer is needed") {
            try? installations.update(record.id) { $0.compatibility = .unsupportedVersion; $0.lastFailure = message }
        } else {
            try? installations.update(record.id) { $0.lastFailure = message }
        }
    }

    func fleetRequest(path: String, method: String, json: [String: String]?) async throws -> (Data, Int) {
        let (data, response) = try await signedRequest(path: path, method: method, json: json)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// One entry of the host's file browser.
struct HermesFileRow: Identifiable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int?
    var id: String { path }
}

extension HermesConnection {
    /// Lists a folder on the host (the file browser's own
    /// route). An empty path lists the root it offers.
    func fsList(path: String) async throws -> [HermesFileRow] {
        let (data, response) = try await signedRequest(
            path: "api/fs/list",
            query: [URLQueryItem(name: "path", value: path),
                    URLQueryItem(name: "profile", value: currentProfile)])
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["entries"] as? [[String: Any]] else {
            throw HermesFailure.failure("Hermes would not list that folder.")
        }
        return entries.compactMap { entry in
            guard let path = entry["path"] as? String else { return nil }
            let name = (entry["name"] as? String)
                ?? path.split(separator: "/").last.map(String.init) ?? path
            let isDirectory = (entry["is_dir"] as? Bool)
                ?? (entry["isDirectory"] as? Bool)
                ?? ((entry["type"] as? String) == "directory")
            return HermesFileRow(path: path, name: name, isDirectory: isDirectory,
                                 size: entry["size"] as? Int)
        }
    }

    /// Reads a text file on the host. Throws for binaries —
    /// the route says so itself.
    func fsReadText(path: String) async throws -> String {
        let (data, response) = try await signedRequest(
            path: "api/fs/read-text",
            query: [URLQueryItem(name: "path", value: path),
                    URLQueryItem(name: "profile", value: currentProfile)])
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["binary"] as? Bool) != true,
              let text = object["text"] as? String else {
            throw HermesFailure.failure("That file cannot be shown as text.")
        }
        return text
    }
}
