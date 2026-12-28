import Testing
import Foundation
import Security
@testable import Hermes

/// Scripted fleet transport: records every request and replays canned
/// responses. No network, no Keychain.
@MainActor
private final class ScriptedFleetTransport: FleetTransport {
    var responses: [String: (Data, Int)] = [:]
    private(set) var requests: [(method: String, path: String)] = []
    var beforeReply: (() -> Void)?

    func fleetRequest(path: String, method: String, json: [String: String]?) async throws -> (Data, Int) {
        requests.append((method, path))
        beforeReply?()
        return responses[method + " " + path] ?? (Data(#"{"detail":"Not Found"}"#.utf8), 404)
    }

    func respond(_ method: String, _ path: String, _ body: String, status: Int = 200) {
        responses[method + " " + path] = (Data(body.utf8), status)
    }
}

private func server(address: String = "https://a.example.ts.net", user: String = "someone",
                    password: String = "secret-a", install: String? = "install-a",
                    profile: String? = "work") -> StoredHermesServer {
    StoredHermesServer(address: address, username: user, password: password,
                       installID: install, version: "1.0.4", profile: profile)
}

private func status(install: String?, version: String? = "1.0.4") throws -> HermesStatus {
    var object: [String: Any] = ["auth_required": true, "auth_providers": ["basic"]]
    if let install { object["install_id"] = install }
    if let version { object["version"] = version }
    return try JSONDecoder().decode(HermesStatus.self, from: JSONSerialization.data(withJSONObject: object))
}

private func outgoing(_ server: StoredHermesServer, session: String = "s1",
                      delivery: OutgoingDelivery, kind: PendingWorkItem.Kind = .message) -> PendingWorkItem {
    PendingWorkItem(id: UUID(), kind: kind, target: OutgoingTarget(server: server, session: session), delivery: delivery)
}

@Suite("Host lifecycle parity")
@MainActor
struct HostLifecycleParityTests {

    // MARK: Identity and owner keys

    @Test("Installation identity is never minted from blank or missing values")
    func installationIdentityFailsClosed() {
        #expect(InstallationID(nil) == nil)
        #expect(InstallationID("   ") == nil)
        #expect(InstallationID("abc\n")?.rawValue == "abc")
        #expect(OwnerKey(server: server(install: nil)) == nil)
        #expect(HostIdentity(server(install: nil)).isSameHost(as: HostIdentity(server(install: nil))) == false)
    }

    @Test("Identical profile names on two installations produce distinct owner keys")
    func identicalProfilesAcrossHosts() throws {
        let a = try #require(OwnerKey(server: server(install: "install-a", profile: "work")))
        let b = try #require(OwnerKey(server: server(address: "https://b.example.ts.net", install: "install-b", profile: "work")))
        #expect(a != b)
        #expect(a.rawValue != b.rawValue)
        // Same address and account, different proved installation: still distinct.
        let replaced = try #require(OwnerKey(server: server(install: "install-z", profile: "work")))
        #expect(replaced.rawValue != a.rawValue)
        #expect(!HostIdentity(server(install: "install-a")).isSameHost(as: HostIdentity(server(install: "install-z"))))
    }

    @Test("Length-prefixed owner keys cannot collide through delimiters")
    func ownerKeyDelimiterCollision() throws {
        let host1 = HostIdentity(address: "https://h", username: "ab", installID: InstallationID("i"), hostVersion: nil)
        let host2 = HostIdentity(address: "https://h", username: "a", installID: InstallationID("i"), hostVersion: nil)
        let k1 = try #require(OwnerKey(host: host1, profile: "c"))
        let k2 = try #require(OwnerKey(host: host2, profile: "bc"))
        #expect(k1.rawValue != k2.rawValue)
    }

    @Test("Personalization owner must be a canonical UUID and is data scope only")
    func personalizationOwnerCompatibility() throws {
        let canonical = "3f2504e0-4f89-41d3-9a0c-0305e82c3301"
        let key = try #require(OwnerKey(server: server(), personalizationOwner: canonical))
        #expect(key.personalizationOwner?.uuidString.lowercased() == canonical)
        #expect(OwnerKey(server: server(), personalizationOwner: canonical.uppercased()) == nil)
        #expect(OwnerKey(server: server(), personalizationOwner: "not-a-uuid") == nil)
        // The owner never substitutes for a missing installation.
        #expect(OwnerKey(server: server(install: nil), personalizationOwner: canonical) == nil)
    }

    // MARK: Fencing

    @Test("Installation and profile switches fence stale events and replies")
    func fenceDropsStaleWork() async throws {
        let fence = GenerationFence(installation: InstallationID("install-a"), profile: "work")
        let guardrail = ScopedRequestGuard(fence: fence)
        let socketToken = fence.capture()
        #expect(guardrail.accept(socketToken))

        fence.advance(installation: InstallationID("install-a"), profile: "personal")
        #expect(!guardrail.accept(socketToken), "late event from the previous profile must be dropped")

        let profileToken = fence.capture()
        fence.advance(installation: InstallationID("install-b"), profile: "personal")
        #expect(!guardrail.accept(profileToken), "late event from the previous installation must be dropped")

        await #expect(throws: CancellationError.self) {
            _ = try await guardrail.run { _ in
                fence.invalidate()
                return 1
            }
        }
        let value = try await guardrail.run { token in token.installation?.rawValue }
        #expect(value == "install-b")
    }

    @Test("Connection exposes one fence scoped to the configured installation and profile")
    func connectionFenceScope() {
        // No Keychain writes here: the fence itself is exercised directly.
        let connection = HermesConnection(loadSavedServer: false)
        let initial = connection.identityFence.capture()
        #expect(initial.installation == nil)
        #expect(initial.profile == "default")
        connection.identityFence.advance(installation: InstallationID("install-a"), profile: "work")
        #expect(!connection.identityFence.isCurrent(initial))
        let fleet = FleetClient(transport: connection, fence: connection.identityFence)
        _ = fleet
    }

    @Test("A fleet reply that lands after a switch is discarded")
    func fleetReplyAfterSwitchIsDiscarded() async {
        let fence = GenerationFence(installation: InstallationID("install-a"), profile: "work")
        let transport = ScriptedFleetTransport()
        transport.respond("GET", "api/gateway-connections",
                          #"{"ok":true,"registry":{"version":2,"primary":"local","connections":[{"id":"local","kind":"local","label":"This Mac"}]}}"#)
        transport.beforeReply = { fence.advance(installation: InstallationID("install-b"), profile: "work") }
        let client = FleetClient(transport: transport, fence: fence)
        await #expect(throws: FleetError.stale) { _ = try await client.listConnections() }
    }

    // MARK: Store

    @Test("Two installations are stored with separate secrets and selection")
    func twoInstallations() throws {
        let vault = InMemoryInstallationVault()
        let store = InstallationStore(vault: vault)
        let a = try store.add(address: "a.example.ts.net", username: "someone", password: "pa", profile: "work", installID: "install-a")
        let b = try store.add(address: "b.example.ts.net", username: "someone", password: "pb", kind: .cloud,
                              profile: "work", installID: "install-b")
        #expect(store.installations.count == 2)
        #expect(store.selected?.id == a.id)
        #expect(try store.server(for: a.id).password == "pa")
        #expect(try store.server(for: b.id).password == "pb")
        #expect(b.kind == .cloud)
        // The registry carries no password.
        let registryText = try #require(vault.values[InstallationStore.registryKey])
        #expect(!registryText.contains("pa\"") && !registryText.contains("\"pb"))
        #expect(!registryText.contains("password"))
        _ = try store.select(b.id)
        #expect(store.selected?.id == b.id)
        // Reload from storage.
        let reloaded = InstallationStore(vault: vault)
        #expect(reloaded.installations.map(\.id) == [a.id, b.id])
        #expect(reloaded.selected?.id == b.id)
        #expect(throws: InstallationStoreError.duplicate(a.id)) {
            try store.add(address: "https://a.example.ts.net", username: "someone", password: "x")
        }
    }

    @Test("Secrets use the device-only after-first-unlock Keychain class")
    func keychainAccessibility() {
        #expect((KeychainInstallationVault.accessibility as String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
    }

    @Test("Failed Keychain writes publish nothing")
    func failedWritePublishesNothing() {
        let vault = InMemoryInstallationVault()
        vault.failWrites = true
        let store = InstallationStore(vault: vault)
        #expect(throws: InstallationStoreError.storageUnavailable) {
            try store.add(address: "a.example.ts.net", username: "u", password: "p")
        }
        #expect(store.installations.isEmpty)
    }

    @Test("Failed auth and version compatibility are recorded without replacing identity")
    func authAndCompatibility() throws {
        let store = InstallationStore(vault: InMemoryInstallationVault())
        let record = try store.add(address: "a.example.ts.net", username: "u", password: "p")
        try store.recordStatus(record.id, status: status(install: "install-a", version: "0.20.0"))
        #expect(store.record(record.id)?.compatibility == .unsupportedVersion)
        #expect(store.record(record.id)?.installID == "install-a")

        try store.recordStatus(record.id, status: status(install: "install-a", version: "1.0.4"))
        #expect(store.record(record.id)?.compatibility == .supported)

        // A changed host identity is flagged, never adopted.
        try store.recordStatus(record.id, status: status(install: "install-other"))
        #expect(store.record(record.id)?.compatibility == .identityMismatch)
        #expect(store.record(record.id)?.installID == "install-a")

        try store.recordAuthFailure(record.id, message: "The dashboard refused that username and password.")
        #expect(store.record(record.id)?.auth == .refused)
        try store.recordSignedIn(record.id)
        #expect(store.record(record.id)?.auth == .signedIn)

        let fresh = try store.add(address: "b.example.ts.net", username: "u", password: "p")
        try store.recordStatus(fresh.id, status: status(install: nil))
        #expect(store.record(fresh.id)?.compatibility == .missingIdentity)
        #expect(store.record(fresh.id)?.installID == nil)
    }

    @Test("Local disconnect, reconnect and unlink never touch other installations")
    func localLifecycle() throws {
        let vault = InMemoryInstallationVault()
        let store = InstallationStore(vault: vault)
        let a = try store.add(address: "a.example.ts.net", username: "u", password: "pa")
        let b = try store.add(address: "b.example.ts.net", username: "u", password: "pb")
        try store.disconnect(a.id)
        #expect(store.record(a.id)?.manuallyDisconnected == true)
        #expect(try store.server(for: a.id).password == "pa", "disconnect keeps credentials")
        try store.reconnect(a.id)
        #expect(store.record(a.id)?.manuallyDisconnected == false)

        #expect(throws: InstallationStoreError.pendingWork(2)) {
            try store.unlink(a.id, pendingCount: 2, removeLocalData: false)
        }
        #expect(store.record(a.id) != nil)
        let receipt = try store.unlink(a.id, pendingCount: 0, removeLocalData: false)
        #expect(receipt.remoteMutations == 0)
        #expect(store.record(a.id) == nil)
        #expect(vault.values[InstallationStore.secretKey(a.id)] == nil)
        #expect(vault.values[InstallationStore.secretKey(b.id)] == "pb")
        #expect(store.selected?.id == b.id)
    }

    // MARK: Migration

    @Test("Single-server migration preserves credentials, identity and profile, idempotently")
    func migrationPreservesRecord() throws {
        let legacy = server(password: "verbatim pass ✓")
        let encoded = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        let vault = InMemoryInstallationVault([InstallationMigration.legacyKey: encoded])
        let store = InstallationStore(vault: vault)

        let first = InstallationMigration.run(vault: vault, store: store)
        let id = try #require(first.installationID)
        guard case .migrated = first.outcome else { Issue.record("expected migration"); return }
        let migrated = try store.server(for: id)
        #expect(migrated == legacy)
        #expect(store.selected?.id == id)
        #expect(vault.values[InstallationMigration.legacyKey] == encoded, "legacy record is never deleted or rewritten")

        let second = InstallationMigration.run(vault: vault, store: InstallationStore(vault: vault))
        #expect(second.outcome == .alreadyMigrated(id))
        #expect(InstallationStore(vault: vault).installations.count == 1)

        #expect(InstallationMigration.migrate(legacy: nil, into: store).outcome == .nothingToMigrate)
    }

    @Test("Migration never retargets or replays pending outbox and approvals")
    func migrationPendingWork() throws {
        let legacy = server()
        let store = InstallationStore(vault: InMemoryInstallationVault())
        let waiting = outgoing(legacy, delivery: .waiting)
        let uncertain = outgoing(legacy, delivery: .unconfirmed)
        let approval = outgoing(legacy, delivery: .waiting, kind: .approval)
        let otherProfile = outgoing(server(profile: "personal"), delivery: .waiting)
        let otherInstall = outgoing(server(install: "install-z"), delivery: .waiting)
        let otherHost = outgoing(server(address: "https://b.example.ts.net", install: "install-b"), delivery: .unconfirmed)
        let unproved = outgoing(server(install: nil), delivery: .waiting)
        let report = InstallationMigration.migrate(
            legacy: legacy, into: store,
            pending: [waiting, uncertain, approval, otherProfile, otherInstall, otherHost, unproved])
        #expect(report.dispositions[waiting.id] == .retained)
        #expect(report.dispositions[approval.id] == .retained)
        #expect(report.dispositions[uncertain.id] == .keptUnconfirmed)
        #expect(report.dispositions[otherProfile.id] == .retainedOtherProfile)
        #expect(report.dispositions[otherInstall.id] == .quarantined)
        #expect(report.dispositions[otherHost.id] == .quarantined)
        #expect(report.dispositions[unproved.id] == .quarantined, "missing identity is never silently adopted")
        #expect(report.quarantinedCount == 3)
        #expect(report.unconfirmedCount == 1)
        // Targets are untouched: no item was relabeled.
        #expect(otherHost.target.server == "https://b.example.ts.net")
        #expect(uncertain.target.matchesOriginalProfile(legacy))
    }

    @Test("Migrating into a store that already holds another installation keeps both")
    func migrationAlongsideExisting() throws {
        let vault = InMemoryInstallationVault()
        let store = InstallationStore(vault: vault)
        let existing = try store.add(address: "b.example.ts.net", username: "someone", password: "pb", installID: "install-b")
        let report = InstallationMigration.migrate(legacy: server(), into: store)
        let id = try #require(report.installationID)
        #expect(id != existing.id)
        #expect(store.installations.count == 2)
        #expect(store.selected?.id == existing.id, "migration does not steal the existing selection")
        #expect(try store.server(for: existing.id).password == "pb")
    }

    // MARK: Fleet

    @Test("Fleet registry decodes without secrets and flags the gateway surface")
    func fleetRegistryAndSurface() async throws {
        let fence = GenerationFence()
        let transport = ScriptedFleetTransport()
        let client = FleetClient(transport: transport, fence: fence)
        await #expect(throws: FleetError.unsupportedOnThisSurface) { _ = try await client.listConnections() }

        transport.respond("GET", "api/gateway-connections", #"""
        {"ok":true,"registry":{"version":2,"primary":"local","launchMode":"primary","lastUsed":"local",
         "secureTokenStorage":true,
         "connections":[{"id":"local","kind":"local","label":"This Mac"},
                        {"id":"r1","kind":"remote","label":"Studio","url":"https://studio.example","authMode":"token","tokenSet":true,"tokenPreview":"…abc123","headerNames":["X-Extra"]},
                        {"id":"c1","kind":"cloud","label":"Cloud one","url":"https://c1.example","authMode":"oauth","cloudAccountId":"acct","cloudMachineId":"m1","autoDiscovered":true},
                        {"id":"h1","kind":"remote","label":"Adopted","url":"https://h1.example","cloudAccountId":"acct","cloudMachineId":"m2"}],
         "quarantined":[{"reason":"bad url","label":"Broken"}],
         "disconnectedCloudMachines":[{"accountId":"acct","machineId":"m9"}]}}
        """#)
        let registry = try await client.listConnections()
        #expect(registry.connections.count == 4)
        #expect(registry.connections[0].isUnlinkable == false)
        #expect(registry.connections[1].tokenPreview == "…abc123")
        #expect(registry.connections[3].isAdoptedHandSaved)
        #expect(registry.connections[2].isAdoptedHandSaved == false)
        #expect(registry.quarantined.count == 1)
        #expect(registry.disconnectedCloudMachines == [DisconnectedCloudMachine(accountId: "acct", machineId: "m9")])
    }

    @Test("Stale, unreachable and missing fleet entries are never shown as healthy")
    func fleetHealthClassification() {
        let now = Date(timeIntervalSince1970: 10_000)
        let fresh = (now.timeIntervalSince1970 - 5) * 1000
        let old = (now.timeIntervalSince1970 - 600) * 1000
        let running = CloudMachine(id: "m1", accountId: "acct", connectionId: "c1")
        let ready = CloudAccountListing(machines: [running], state: .ready, listedAt: fresh)
        #expect(FleetHealth.classify(running, in: ready, now: now) == .live)
        #expect(FleetHealth.classify(CloudMachine(id: "s", isSelf: true), in: ready, now: now) == .thisGateway)
        #expect(FleetHealth.classify(CloudMachine(id: "m", status: "STOPPED", asleep: true), in: ready, now: now) == .asleep)
        #expect(FleetHealth.classify(CloudMachine(id: "m", status: "UNKNOWN", missing: true, asleep: true), in: ready, now: now) == .missing)
        #expect(FleetHealth.classify(CloudMachine(id: "m", disconnected: true), in: ready, now: now) == .disconnected)

        let stale = CloudAccountListing(machines: [running], state: .ready, listedAt: old)
        #expect(FleetHealth.classify(running, in: stale, now: now).isStale)
        let failed = CloudAccountListing(machines: [running], state: .error, error: "Portal down", listedAt: nil)
        #expect(FleetHealth.classify(running, in: failed, now: now) == .unverified(reason: "Portal down"))
        let never = CloudAccountListing(machines: [running], state: .idle, listedAt: nil)
        #expect(FleetHealth.classify(running, in: never, now: now).isStale)
    }

    @Test("Saved cloud rows not vouched for by a complete listing are flagged")
    func unvouchedRows() throws {
        let registryJSON = #"""
        {"version":2,"primary":"local","connections":[
          {"id":"local","kind":"local","label":"This Mac"},
          {"id":"c1","kind":"cloud","label":"One","cloudAccountId":"acct","cloudMachineId":"m1","autoDiscovered":true},
          {"id":"c2","kind":"cloud","label":"Two","cloudAccountId":"acct","cloudMachineId":"m2","autoDiscovered":true},
          {"id":"r1","kind":"remote","label":"Plain"}]}
        """#
        let registry = try JSONDecoder().decode(GatewayConnectionsRegistry.self, from: Data(registryJSON.utf8))
        let account = CloudAccountListing.Account(id: "acct", label: nil, canConnect: true)
        let complete = CloudMachinesSnapshot(accounts: [CloudAccountListing(
            account: account, machines: [CloudMachine(id: "m1", accountId: "acct", connectionId: "c1")],
            state: .ready, listedAt: 1)])
        #expect(FleetHealth.unvouchedRows(registry, snapshot: complete).map(\.id) == ["c2"])
        let incomplete = CloudMachinesSnapshot(accounts: [CloudAccountListing(
            account: account, machines: [CloudMachine(id: "m1")], state: .error, error: "x", listedAt: nil)])
        #expect(FleetHealth.unvouchedRows(registry, snapshot: incomplete).map(\.id) == ["c1", "c2"])
        #expect(FleetHealth.unvouchedRows(registry, snapshot: CloudMachinesSnapshot(accounts: [])).map(\.id) == ["c1", "c2"])
    }

    @Test("Unlink is a registry DELETE only; remote deletion is separate and confirmed")
    func unlinkVersusRemoteDelete() async throws {
        let fence = GenerationFence(installation: InstallationID("install-a"), profile: "work")
        let transport = ScriptedFleetTransport()
        let client = FleetClient(transport: transport, fence: fence)
        let after = #"{"ok":true,"registry":{"version":2,"primary":"local","connections":[{"id":"local","kind":"local","label":"This Mac"}],"disconnectedCloudMachines":[{"accountId":"acct","machineId":"m1"}]}}"#
        transport.respond("DELETE", "api/gateway-connections/c1", after)
        let row = try JSONDecoder().decode(GatewayConnectionRow.self, from: Data(
            #"{"id":"c1","kind":"cloud","label":"One","cloudAccountId":"acct","cloudMachineId":"m1","autoDiscovered":true}"#.utf8))
        let registry = try await client.unlinkConnection(row)
        #expect(registry.disconnectedCloudMachines.contains(DisconnectedCloudMachine(accountId: "acct", machineId: "m1")))
        #expect(transport.requests.map { "\($0.method) \($0.path)" } == ["DELETE api/gateway-connections/c1"])
        #expect(!transport.requests.contains { $0.path.hasPrefix("api/profiles") })

        // The attached gateway's own row cannot be unlinked; nothing is sent.
        let local = try JSONDecoder().decode(GatewayConnectionRow.self, from: Data(#"{"id":"local","kind":"local","label":"This Mac"}"#.utf8))
        await #expect(throws: FleetError.cannotUnlinkAttachedGateway) { _ = try await client.unlinkConnection(local) }
        #expect(transport.requests.count == 1)

        // Missing NoSuchConnection is a missing entry, not an unsupported surface.
        transport.respond("DELETE", "api/gateway-connections/gone", #"{"detail":"gone"}"#, status: 404)
        let gone = try JSONDecoder().decode(GatewayConnectionRow.self, from: Data(#"{"id":"gone","kind":"remote","label":"Gone"}"#.utf8))
        await #expect(throws: FleetError.notFound) { _ = try await client.unlinkConnection(gone) }

        // Remote deletion refuses unconfirmed, default, or another installation's scope.
        let wrongName = RemoteProfileDeletionConfirmation(installation: InstallationID("install-a")!, profile: "work", typedName: "wor")
        await #expect(throws: FleetError.confirmationMismatch) { try await client.deleteRemoteProfile(wrongName) }
        let otherInstall = RemoteProfileDeletionConfirmation(installation: InstallationID("install-b")!, profile: "work", typedName: "work")
        await #expect(throws: FleetError.confirmationMismatch) { try await client.deleteRemoteProfile(otherInstall) }
        let defaultProfile = RemoteProfileDeletionConfirmation(installation: InstallationID("install-a")!, profile: "default", typedName: "default")
        await #expect(throws: FleetError.confirmationMismatch) { try await client.deleteRemoteProfile(defaultProfile) }
        #expect(!transport.requests.contains { $0.path.hasPrefix("api/profiles") })

        transport.respond("DELETE", "api/profiles/work", #"{"ok":true}"#)
        let confirmed = RemoteProfileDeletionConfirmation(installation: InstallationID("install-a")!, profile: "work", typedName: "work")
        try await client.deleteRemoteProfile(confirmed)
        #expect(transport.requests.last.map { "\($0.method) \($0.path)" } == "DELETE api/profiles/work")
        #expect(!transport.requests.contains { $0.path.hasPrefix("api/gateway-connections/work") })
    }

    @Test("Local installation unlink sends nothing to any host")
    func localUnlinkIsLocal() throws {
        let connection = HermesConnection(loadSavedServer: false)
        let a = try connection.addInstallation(address: "a.example.ts.net", username: "u", password: "pa", kind: .remote, label: "A")
        let b = try connection.addInstallation(address: "b.example.ts.net", username: "u", password: "pb", kind: .cloud, label: "B")
        #expect(connection.installations.installations.count == 2)
        let receipt = try connection.unlinkInstallation(b.id, removeLocalData: false)
        #expect(receipt.remoteMutations == 0)
        #expect(connection.installations.record(b.id) == nil)
        #expect(connection.installations.record(a.id) != nil)
        #expect(connection.state == .notConfigured, "no connection was opened")
    }

    @Test("Cloud listing decodes missing, self and disconnected rows")
    func cloudSnapshotDecode() throws {
        let json = #"""
        {"portalBaseUrl":"https://portal.example","canDisconnect":true,"self":{"machineId":"m0"},
         "accounts":[{"account":{"id":"acct","label":"Me","canConnect":true,"canCreate":false},
           "machines":[{"id":"m0","name":"Self","status":"RUNNING","accountId":"acct","connectionId":null,"missing":false,"self":true,"disconnected":false,"asleep":false},
                       {"id":"m1","name":"Gone","status":"UNKNOWN","health":"UNKNOWN","accountId":"acct","connectionId":"c1","missing":true,"self":false,"disconnected":false,"asleep":true}],
           "state":"ready","error":null,"errorCode":null,"listedAt":1700000000000}]}
        """#
        let snapshot = try JSONDecoder().decode(CloudMachinesSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.selfIdentity?.machineId == "m0")
        let listing = try #require(snapshot.accounts.first)
        #expect(listing.isComplete)
        #expect(listing.machines[0].isSelf)
        #expect(listing.machines[1].missing && listing.machines[1].connectionId == "c1")
    }

    @Test("Diagnostics summarise without credentials or full identity")
    func diagnosticsRedaction() throws {
        let store = InstallationStore(vault: InMemoryInstallationVault())
        let record = try store.add(address: "http://192.168.1.4:9119", username: "u", password: "hunter2",
                                   installID: "0123456789abcdef0123456789abcdef")
        let diagnostics = ConnectionDiagnostics(record: record)
        #expect(diagnostics.transport == .privateHTTP)
        #expect(diagnostics.installationIdentity == "…abcdef")
        #expect(!String(describing: diagnostics).contains("hunter2"))
        #expect(record.kind == .local)
    }
}
