import Compression
import LocalAuthentication
import Security
import XCTest
import UIKit
@testable import Hermes

// Fixtures are synthetic: no real profile, credential or conversation is used.

private struct TarMember {
    var name: String
    var type: UInt8 = UInt8(ascii: "0")
    var body: [UInt8] = Array("fixture\n".utf8)
    var link = ""
    var gnu = true
}

private enum ArchiveFixture {
    /// Produced by the installed Hermes v1.0.4 `archive_safe.make_targz` (GNU
    /// format) from a throwaway folder: a directory tree, a path over 100
    /// characters, a hand-named `config.yaml.bak-my-note` and an internal link.
    static let hostWriter = "H4sIABkeJGsC/+2Yu26DMBRAPfcr/APA9QuvXTpUJarUTh1JC4nFqwIihX59QUyFBgnxksI9ixcWdOxzZYfmWl7ywPrOs9DEgUMWAGq0Uu3qtitw2a4thCnBGDANghFggmlOqCIrcClKP6eU/JyNnw98V38WhuTuCDv+P7M0NCe78pPYPvqRlVRWmpXBZP+ulLf9M97xr6VwCQX0v8LvBzltDD8QZId0z38SJFlugmLOQTC+/6pJAvZ/S/+Hp8Pr24edfM3jf7D/oDr+XSE09n8NMP3Y/975r6zYpNF2/eeguCCULxEjPP+D/ovIxHEx7zVw/PyXUguc/xv69yfgTPYvAKSL/tfAdmzn0cvSkzdn8fv+G8c3VuCc/9kL9S7RihHqrekf5/9s5/84AYcg9+Z/fP8FA+z/fvov/uk/x/7vsv/vL8+et8hND9mw/8Pvf7zff8D3vzW44uMfgiAIgiDIrvgFtFf0RwAoAAA="

    static func header(name: String, size: Int, type: UInt8, link: String, gnu: Bool) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ offset: Int, _ length: Int) {
            for (index, byte) in Array(text.utf8.prefix(length)).enumerated() { header[offset + index] = byte }
        }
        put(name, 0, 100)
        put("0000644", 100, 7); put("0000000", 108, 7); put("0000000", 116, 7)
        put(String(format: "%011o", size), 124, 11)
        put("00000000000", 136, 11)
        header[156] = type
        put(link, 157, 100)
        if gnu {
            put("ustar ", 257, 6); header[263] = 0x20; header[264] = 0
        } else {
            put("ustar", 257, 5); header[262] = 0; put("00", 263, 2)
        }
        for index in 148..<156 { header[index] = 0x20 }
        let sum = header.reduce(0) { $0 + Int($1) }
        put(String(format: "%06o", sum), 148, 6)
        header[154] = 0; header[155] = 0x20
        return header
    }

    static func padded(_ bytes: [UInt8]) -> [UInt8] {
        bytes + [UInt8](repeating: 0, count: (512 - bytes.count % 512) % 512)
    }

    static func tar(_ members: [TarMember], terminate: Bool = true) -> [UInt8] {
        var out: [UInt8] = []
        for member in members {
            out += header(name: member.name, size: member.type == UInt8(ascii: "0") ? member.body.count : 0,
                          type: member.type, link: member.link, gnu: member.gnu)
            if member.type == UInt8(ascii: "0") { out += padded(member.body) }
        }
        if terminate { out += [UInt8](repeating: 0, count: 1024) }
        return out
    }

    static func pax(_ path: String, then member: TarMember) -> [UInt8] {
        let record = " path=\(path)\n"
        var length = record.utf8.count + 1
        while "\(length)\(record)".utf8.count != length { length += 1 }
        let body = Array("\(length)\(record)".utf8)
        return header(name: "PaxHeader", size: body.count, type: UInt8(ascii: "x"), link: "", gnu: false)
            + padded(body) + tar([member])
    }

    static func gzip(_ raw: [UInt8]) -> Data {
        let capacity = raw.count + 4096
        var destination = [UInt8](repeating: 0, count: capacity)
        let count = raw.withUnsafeBufferPointer { source in
            destination.withUnsafeMutableBufferPointer { target in
                compression_encode_buffer(target.baseAddress!, capacity, source.baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        precondition(count > 0)
        var crc = ArchiveCRC32()
        raw.withUnsafeBytes { crc.update($0) }
        var out: [UInt8] = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]
        out += destination[0..<count]
        for value in [crc.checksum, UInt32(truncatingIfNeeded: raw.count)] {
            out += [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24 & 0xFF)]
        }
        return Data(out)
    }

    static func archive(_ members: [TarMember]) -> Data { gzip(tar(members)) }

    static var profile: [TarMember] {
        [TarMember(name: "work/", type: UInt8(ascii: "5"), body: []),
         TarMember(name: "work/memories/", type: UInt8(ascii: "5"), body: []),
         TarMember(name: "work/memories/MEMORY.md"),
         TarMember(name: "work/config.yaml"),
         TarMember(name: "work/skills/demo/SKILL.md")]
    }
}

@MainActor
private final class FakeAuthenticator: AppLockAuthenticating {
    var availabilityValue: AppLockAvailability = .available(.faceID)
    var results: [AppLockAuthResult] = []
    private(set) var calls = 0

    func availability() -> AppLockAvailability { availabilityValue }
    func authenticate(reason: String) async -> AppLockAuthResult {
        calls += 1
        return results.isEmpty ? .failed : results.removeFirst()
    }
}

@MainActor
private final class FakePersonalizationReset: PersonalizationResetCoordinating {
    func availability(for scope: PersonalizationResetScope) -> PersonalizationResetAvailability { .available }
    func reset(_ scope: PersonalizationResetScope) async throws -> PersonalizationResetReceipt {
        PersonalizationResetReceipt(purged: ["grants"], skipped: ["snapshots"])
    }
}

final class DataControlsSecurityParityTests: XCTestCase {

    // MARK: Archive inspection: valid archives

    func testHostWriterArchiveWithLongNamesAndInternalLinkPasses() throws {
        let data = try XCTUnwrap(Data(base64Encoded: ArchiveFixture.hostWriter))
        let summary = try ProfileArchiveInspector.inspect(data)
        XCTAssertEqual(summary.root, "fixture-profile")
        XCTAssertEqual(summary.fileCount, 3)
        XCTAssertEqual(summary.linkCount, 1)
        XCTAssertEqual(summary.directoryCount, 5)
        XCTAssertEqual(summary.topLevelItems, ["config.yaml.bak-my-note", "memories", "memory-link", "skills"])
    }

    func testSyntheticArchiveSummaryAndPaxPath() throws {
        let summary = try ProfileArchiveInspector.inspect(ArchiveFixture.archive(ArchiveFixture.profile))
        XCTAssertEqual(summary.root, "work")
        XCTAssertEqual(summary.fileCount, 3)
        XCTAssertEqual(summary.directoryCount, 2)
        XCTAssertEqual(summary.contentBytes, 3 * 8)
        XCTAssertEqual(summary.topLevelItems, ["config.yaml", "memories", "skills"])

        let long = "work/" + String(repeating: "n", count: 140) + "/notes.md"
        let pax = ArchiveFixture.pax(long, then: TarMember(name: "truncated-name", gnu: false))
        let paxSummary = try ProfileArchiveInspector.inspect(ArchiveFixture.gzip(pax))
        XCTAssertEqual(paxSummary.root, "work")
        XCTAssertEqual(paxSummary.fileCount, 1)

        let escaping = ArchiveFixture.pax("work/../../escape", then: TarMember(name: "work/ok", gnu: false))
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.gzip(escaping))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .unsafePath("work/../../escape"))
        }
    }

    // MARK: Archive inspection: unsafe paths and members

    func testUnsafeArchivePathsAreRefused() {
        for path in ["/etc/passwd", "../outside", "work/../../outside", "work/a\\b", "./", "work/..//x"] {
            let data = ArchiveFixture.archive([TarMember(name: "work/", type: UInt8(ascii: "5"), body: []), TarMember(name: path)])
            XCTAssertThrowsError(try ProfileArchiveInspector.inspect(data), path) { error in
                guard case .unsafePath = error as? ProfileArchiveError else { return XCTFail("\(path): \(error)") }
            }
        }
    }

    func testLinksAndSpecialMembersOutsideTheProfileAreRefused() {
        let base = TarMember(name: "work/", type: UInt8(ascii: "5"), body: [])
        for target in ["../../etc/passwd", "/etc/passwd", "../other/file", ""] {
            let data = ArchiveFixture.archive([base, TarMember(name: "work/link", type: UInt8(ascii: "2"), body: [], link: target)])
            XCTAssertThrowsError(try ProfileArchiveInspector.inspect(data), target) {
                XCTAssertEqual($0 as? ProfileArchiveError, .unsafeLink("work/link"))
            }
        }
        let inside = ArchiveFixture.archive([base, TarMember(name: "work/a/link", type: UInt8(ascii: "2"), body: [], link: "../memories/MEMORY.md")])
        XCTAssertNoThrow(try ProfileArchiveInspector.inspect(inside))
        for type in ["1", "3", "4", "6"] {
            let data = ArchiveFixture.archive([base, TarMember(name: "work/special", type: UInt8(ascii: Unicode.Scalar(type)!), body: [], link: "work/x")])
            XCTAssertThrowsError(try ProfileArchiveInspector.inspect(data), type) {
                XCTAssertEqual($0 as? ProfileArchiveError, .unsupportedMember("work/special"))
            }
        }
    }

    func testArchiveMustBeOneProfileFolder() {
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.archive([TarMember(name: "work/a"), TarMember(name: "other/b")]))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .multipleRoots)
        }
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.archive([TarMember(name: "loose-file.txt")]))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .notSingleDirectory)
        }
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.gzip(ArchiveFixture.tar([])))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .empty)
        }
    }

    func testCredentialStoresInAnExportAreRefused() {
        let private_ = ["work/auth.json", "work/.env", "work/mcp-tokens/server.json", "work/auth.json.bak",
                        "work/Platforms/Pairing/device.json", "work/.env.bak-1", "work/home/.ssh/id_ed25519",
                        "work/browser-profile/Cookies", "work/workspace/meetings/node_token.json"]
        for path in private_ {
            XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.archive([TarMember(name: path)])), path) { error in
                guard case .credentialPath = error as? ProfileArchiveError else { return XCTFail("\(path): \(error)") }
            }
        }
        for path in ["work/config.yaml.bak-my-note", "work/memories/MEMORY.md", "work/auth-notes.md", "work/homework/a.md"] {
            XCTAssertNoThrow(try ProfileArchiveInspector.inspect(ArchiveFixture.archive([TarMember(name: path)])), path)
        }
    }

    // MARK: Archive inspection: malformed data

    func testMalformedArchivesAreRefused() throws {
        let valid = ArchiveFixture.archive(ArchiveFixture.profile)
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(Data("not an archive at all".utf8))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .notGzip)
        }
        var garbage = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
        garbage.append(Data(repeating: 0xFF, count: 64))
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(garbage))

        let truncated = valid.prefix(valid.count / 2)
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(Data(truncated)))

        var badCRC = valid
        badCRC[badCRC.count - 6] ^= 0xFF
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(badCRC)) {
            XCTAssertEqual($0 as? ProfileArchiveError, .integrity)
        }

        var tar = ArchiveFixture.tar(ArchiveFixture.profile)
        tar[0] ^= 0x01 // checksum no longer matches the header
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.gzip(tar))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .badHeader)
        }

        let unterminated = ArchiveFixture.tar(ArchiveFixture.profile, terminate: false)
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(ArchiveFixture.gzip(unterminated))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .truncated)
        }

        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(Data(count: ProfileArchiveInspector.maximumArchiveBytes + 1))) {
            XCTAssertEqual($0 as? ProfileArchiveError, .tooLarge)
        }
        XCTAssertThrowsError(try ProfileArchiveInspector.inspect(valid, maximumExpanded: 1024)) {
            XCTAssertEqual($0 as? ProfileArchiveError, .tooLarge)
        }
    }

    func testExportOutcomeOnlyOffersCheckedArchives() throws {
        let valid = ArchiveFixture.archive(ArchiveFixture.profile)
        let (ready, data) = ProfileExportOutcome.evaluate(status: 200, data: valid)
        guard case .ready(let summary) = ready else { return XCTFail("\(ready)") }
        XCTAssertEqual(summary.fileCount, 3)
        XCTAssertEqual(data, valid)

        let leaking = ArchiveFixture.archive([TarMember(name: "work/.env", body: Array("OPENAI_API_KEY=fixture".utf8))])
        let (refused, none) = ProfileExportOutcome.evaluate(status: 200, data: leaking)
        XCTAssertEqual(refused, .refused(.credentialPath(".env")))
        XCTAssertNil(none)
        XCTAssertFalse(refused.message.contains("OPENAI"))

        XCTAssertEqual(ProfileExportOutcome.evaluate(status: 404, data: Data()).0, .notFound)
        XCTAssertEqual(ProfileExportOutcome.evaluate(status: 501, data: Data()).0, .unsupported)
        XCTAssertEqual(ProfileExportOutcome.evaluate(status: 500, data: valid).0, .failed)
        XCTAssertNil(ProfileExportOutcome.evaluate(status: 500, data: valid).1)
        XCTAssertEqual(ProfileExportOutcome.evaluate(status: 200, data: Data(valid.prefix(40))).1, nil)
        XCTAssertEqual(ProfileExportOutcome.filename(profile: "Work/../x"), "hermes-profile-workx.tar.gz")
        XCTAssertEqual(ProfileExportOutcome.filename(profile: ""), "hermes-profile-export.tar.gz")
    }

    // MARK: Interruption and scope change

    func testInterruptedOrRescopedAttemptCannotDeliver() {
        let first = DataControlsAttempt(scope: "server-a|default")
        XCTAssertTrue(first.accepts(current: "server-a|default", latest: first.id, cancelled: false))
        XCTAssertFalse(first.accepts(current: "server-a|default", latest: first.id, cancelled: true), "cancelled")
        XCTAssertFalse(first.accepts(current: "server-a|work", latest: first.id, cancelled: false), "profile changed")
        XCTAssertFalse(first.accepts(current: nil, latest: first.id, cancelled: false), "signed out")
        let second = DataControlsAttempt(scope: "server-a|default")
        XCTAssertFalse(first.accepts(current: "server-a|default", latest: second.id, cancelled: false), "superseded")
        XCTAssertFalse(first.accepts(current: "server-a|default", latest: nil, cancelled: false), "dismissed")
    }

    func testInterruptedImportAndResetAreUnconfirmedNotRetried() {
        let request = ProfileImportRequest(archive: "/tmp/work.tar.gz", name: "work")
        XCTAssertEqual(request.outcome(status: nil, data: Data(), inventoryAfter: nil), .unconfirmed)
        XCTAssertEqual(MemoryResetReceipt.outcome(status: nil, data: Data(), target: .all, profile: "work"), .unconfirmed)
        XCTAssertTrue(HostMutationOutcome.unconfirmed.message.contains("does not retry"))
    }

    // MARK: Import

    func testImportRequestValidation() {
        let existing = ["default", "work"]
        XCTAssertNil(ProfileImportRequest.make(archive: "relative/work.tar.gz", name: "", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/../etc/work.tar.gz", name: "", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/work\n.tar.gz", name: "", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/work.zip", name: "", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/work.tar.gz", name: "default", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/work.tar.gz", name: "work", existing: existing))
        XCTAssertNil(ProfileImportRequest.make(archive: "/data/work.tar.gz", name: "Bad Name", existing: existing))
        let unnamed = ProfileImportRequest.make(archive: " /data/work.tar.gz ", name: "", existing: existing)
        XCTAssertEqual(unnamed, ProfileImportRequest(archive: "/data/work.tar.gz", name: nil))
        XCTAssertEqual(unnamed?.body["archive"] as? String, "/data/work.tar.gz")
        XCTAssertNil(unnamed?.body["name"])
        let named = ProfileImportRequest.make(archive: "/data/work.tgz", name: "Travel", existing: existing)
        XCTAssertEqual(named?.name, "travel")
        XCTAssertEqual(named?.body["name"] as? String, "travel")
    }

    func testImportReceiptRequiresNameAndInventoryReadback() {
        let request = ProfileImportRequest(archive: "/data/work.tar.gz", name: "travel")
        let ok = Data(#"{"ok": true, "name": "travel", "path": "/Users/fixture/.hermes/profiles/travel", "desktop": null}"#.utf8)
        XCTAssertTrue(request.outcome(status: 200, data: ok, inventoryAfter: ["default", "travel"]).succeeded)
        XCTAssertFalse(request.outcome(status: 200, data: ok, inventoryAfter: ["default"]).succeeded)
        XCTAssertEqual(request.outcome(status: 200, data: ok, inventoryAfter: nil), .unconfirmed)
        let other = Data(#"{"ok": true, "name": "renamed"}"#.utf8)
        XCTAssertEqual(request.outcome(status: 200, data: other, inventoryAfter: ["renamed"]), .unconfirmed)
        XCTAssertEqual(request.outcome(status: 200, data: Data(#"{"ok": false}"#.utf8), inventoryAfter: []), .unconfirmed)
        XCTAssertEqual(request.outcome(status: 200, data: Data("<html>".utf8), inventoryAfter: []), .unconfirmed)
        XCTAssertEqual(request.outcome(status: 404, data: Data(), inventoryAfter: nil), .unsupported)
        let refusal = Data(#"{"detail": "Profile 'travel' already exists at /Users/fixture/.hermes/profiles/travel token=abc123secret"}"#.utf8)
        guard case .refused(let text) = request.outcome(status: 400, data: refusal, inventoryAfter: nil) else { return XCTFail() }
        XCTAssertTrue(text.contains("already exists"))
        XCTAssertFalse(text.contains("/Users/fixture"))
        XCTAssertFalse(text.contains("abc123secret"))
    }

    // MARK: Memory reset

    func testMemoryResetTargetsAndReceipts() {
        XCTAssertEqual(MemoryResetTarget.all.files, ["MEMORY.md", "USER.md"])
        XCTAssertEqual(MemoryResetTarget.memory.files, ["MEMORY.md"])
        XCTAssertEqual(MemoryResetTarget.user.files, ["USER.md"])
        XCTAssertEqual(MemoryResetTarget.user.body["target"] as? String, "user")

        func receipt(_ json: String, _ target: MemoryResetTarget, status: Int = 200) -> HostMutationOutcome {
            MemoryResetReceipt.outcome(status: status, data: Data(json.utf8), target: target, profile: "work")
        }
        XCTAssertTrue(receipt(#"{"ok": true, "deleted": ["MEMORY.md", "USER.md"]}"#, .all).succeeded)
        XCTAssertTrue(receipt(#"{"ok": true, "deleted": ["USER.md"]}"#, .user).succeeded)
        XCTAssertTrue(receipt(#"{"ok": true, "deleted": []}"#, .memory).message.contains("no MEMORY.md"))
        XCTAssertEqual(receipt(#"{"ok": true, "deleted": ["MEMORY.md"]}"#, .user), .unconfirmed, "deleted outside target")
        XCTAssertEqual(receipt(#"{"ok": true, "deleted": ["USER.md", "USER.md"]}"#, .user), .unconfirmed)
        XCTAssertEqual(receipt(#"{"ok": false, "deleted": []}"#, .all), .unconfirmed)
        XCTAssertEqual(receipt(#"{"ok": true}"#, .all), .unconfirmed)
        XCTAssertEqual(receipt("", .all, status: 405), .unsupported)
        guard case .refused(let text) = receipt(#"{"detail": "POST /api/memory/reset requires an explicit profile"}"#, .all, status: 400) else {
            return XCTFail()
        }
        XCTAssertTrue(text.contains("explicit profile"))
    }

    // MARK: Separation and redaction

    func testDestructiveActionsAreSeparatedByTarget() {
        let actions = DataControlAction.allCases
        XCTAssertEqual(Set(actions.map(\.title)).count, actions.count)
        for action in actions where action.target == .thisDevice {
            XCTAssertFalse(action.removesHostData, action.rawValue)
            XCTAssertTrue(action.impact.contains("Hermes keeps") || action.impact.contains("Nothing on Hermes is deleted"), action.rawValue)
        }
        for action in actions where action.target == .host && action != .resetPersonalization {
            XCTAssertFalse(action.removesLocalData, action.rawValue)
        }
        XCTAssertTrue(DataControlAction.resetPersonalization.removesLocalData && DataControlAction.resetPersonalization.removesHostData)
        XCTAssertFalse(DataControlAction.removeSavedConnection.removesHostData)
        XCTAssertFalse(DataControlAction.exportProfile.removesHostData)
        XCTAssertFalse(DataControlAction.importProfile.removesHostData)
        XCTAssertTrue(DataControlAction.deleteRemoteProfile.removesHostData)
        XCTAssertTrue(DataControlAction.exportProfile.impact.contains("credentials"))
        XCTAssertFalse(actions.contains { $0.impact.contains("\u{2014}") }, "no em dashes in user-facing copy")
    }

    func testRedactionMasksSecretsAndHostPaths() {
        let raw = "failed: Bearer abcdefghijklmnop sk-ant-0123456789abcdef password=hunter2 at /Users/fixture/.hermes/profiles/work/auth.json and ~/secret/x"
        let text = DataControlsRedaction.scrub(raw)
        for secret in ["abcdefghijklmnop", "sk-ant-0123456789abcdef", "hunter2", "/Users/fixture", "auth.json", "~/secret"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        XCTAssertTrue(text.hasPrefix("failed:"))
        XCTAssertLessThanOrEqual(DataControlsRedaction.scrub(String(repeating: "word ", count: 200)).count, 161)
        XCTAssertNil(DataControlsRedaction.hostDetail(Data("not json".utf8)))
    }

    @MainActor
    func testPersonalizationResetIsDelegatedAndUnsupportedByDefault() {
        let scope = PersonalizationResetScope(server: "https://fixture.invalid", profile: "work")
        let previous = PersonalizationResetRegistry.coordinator
        defer { PersonalizationResetRegistry.coordinator = previous }
        PersonalizationResetRegistry.coordinator = nil
        guard case .unsupported(let reason) = PersonalizationResetRegistry.availability(for: scope) else { return XCTFail() }
        XCTAssertTrue(reason.contains("personalization service"))
        let fake = FakePersonalizationReset()
        PersonalizationResetRegistry.coordinator = fake
        XCTAssertEqual(PersonalizationResetRegistry.availability(for: scope), .available)
    }

    // MARK: Local data

    func testClearingCacheIsBlockedByPendingMessagesForThatServer() {
        XCTAssertNotNil(LocalCacheClearPolicy.blocker(outboxServers: ["https://a.invalid", "https://b.invalid"], server: "https://a.invalid"))
        XCTAssertNil(LocalCacheClearPolicy.blocker(outboxServers: ["https://b.invalid"], server: "https://a.invalid"))
        XCTAssertNil(LocalCacheClearPolicy.blocker(outboxServers: [], server: "https://a.invalid"))
    }

    func testLegacyUnscopedActivityArtifactIsRemovedOnlyAfterMigration() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: directory) }
        let legacy = directory.appendingPathComponent(LocalDataHygiene.legacyActivityFile)
        let current = directory.appendingPathComponent(LocalDataHygiene.activityFile)

        XCTAssertEqual(LocalDataHygiene.removeLegacyActivityArtifact(in: directory), .absent)

        try Data("[]".utf8).write(to: legacy)
        try Data("[]".utf8).write(to: current)
        XCTAssertEqual(LocalDataHygiene.removeLegacyActivityArtifact(in: directory), .retained, "current file still unscoped")
        XCTAssertTrue(fm.fileExists(atPath: legacy.path))

        try Data(#"{"owner": {"address": "https://fixture.invalid", "username": "u"}, "entries": []}"#.utf8).write(to: current)
        XCTAssertEqual(LocalDataHygiene.removeLegacyActivityArtifact(in: directory), .removed)
        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
        XCTAssertTrue(fm.fileExists(atPath: current.path), "owned history is never touched")

        try Data("[]".utf8).write(to: legacy)
        try fm.removeItem(at: current)
        XCTAssertEqual(LocalDataHygiene.removeLegacyActivityArtifact(in: directory), .removed)

        let elsewhere = directory.appendingPathComponent("elsewhere.json")
        try Data("keep".utf8).write(to: elsewhere)
        try fm.createSymbolicLink(at: legacy, withDestinationURL: elsewhere)
        XCTAssertEqual(LocalDataHygiene.removeLegacyActivityArtifact(in: directory), .retained, "links are not followed")
        XCTAssertTrue(fm.fileExists(atPath: elsewhere.path))
    }

    func testDiagnosticFilesAreProtectedAndExcludedFromBackup() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: directory) }
        let file = directory.appendingPathComponent("narration-diag.log")
        try Data("fixture line\n".utf8).write(to: file)
        LocalDataHygiene.protectDiagnosticFile(file)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        if let protection = try fm.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        }
        LocalDataHygiene.protectDiagnosticFile(directory.appendingPathComponent("missing.log"))
        XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent("missing.log").path), "never creates files")
        XCTAssertEqual(Set(LocalDataHygiene.diagnosticFiles), ["subagent-capture.jsonl", "narration-diag.log", "host-trace.log"])
    }

    // MARK: Keychain accessibility

    private func keychainKey() -> String {
        let key = "test.p7.\(UUID().uuidString)"
        addTeardownBlock { Keychain.set(nil, forKey: key) }
        return key
    }

    private func addLegacyItem(_ key: String, value: String) throws {
        var attributes = Keychain.baseQuery(key)
        attributes[kSecValueData as String] = Data(value.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(attributes as CFDictionary, nil)
        try XCTSkipIf(status == errSecMissingEntitlement, "Keychain unavailable to this test host")
        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(try Keychain.accessibilityClass(forKey: key), kSecAttrAccessibleWhenUnlocked as String)
    }

    func testKeychainWritesDeviceOnlyAfterFirstUnlock() throws {
        let key = keychainKey()
        XCTAssertTrue(Keychain.set("fixture-value", forKey: key))
        XCTAssertEqual(try Keychain.accessibilityClass(forKey: key), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(Keychain.accessibility, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(Keychain.string(forKey: key), "fixture-value")
        XCTAssertTrue(Keychain.set(nil, forKey: key))
        XCTAssertNil(try Keychain.checkedString(forKey: key))
        XCTAssertNil(try Keychain.accessibilityClass(forKey: key))
    }

    func testKeychainUpdateMigratesAnOlderAccessibilityClass() throws {
        let key = keychainKey()
        try addLegacyItem(key, value: "old")
        XCTAssertTrue(Keychain.set("new", forKey: key))
        XCTAssertEqual(Keychain.string(forKey: key), "new")
        XCTAssertEqual(try Keychain.accessibilityClass(forKey: key), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testKeychainLaunchMigrationKeepsTheValue() throws {
        let key = keychainKey()
        XCTAssertEqual(Keychain.migrateAccessibility(forKey: key), .absent)
        try addLegacyItem(key, value: "kept")
        XCTAssertEqual(Keychain.migrateAccessibility(forKey: key), .migrated)
        XCTAssertEqual(Keychain.string(forKey: key), "kept")
        XCTAssertEqual(try Keychain.accessibilityClass(forKey: key), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(Keychain.migrateAccessibility(forKey: key), .current)
    }

    // MARK: Lock state machine

    @MainActor
    func testLockCurtainPreservesPriorWindowAccessibility() {
        let visible = UIWindow(frame: .zero)
        let hidden = UIWindow(frame: .zero)
        let later = UIWindow(frame: .zero)
        visible.accessibilityElementsHidden = false
        hidden.accessibilityElementsHidden = true
        later.accessibilityElementsHidden = false
        let curtain = AppLockAccessibilityCurtain()
        curtain.conceal([visible, hidden])
        curtain.conceal([visible, hidden, later])
        XCTAssertTrue(visible.accessibilityElementsHidden)
        XCTAssertTrue(hidden.accessibilityElementsHidden)
        XCTAssertTrue(later.accessibilityElementsHidden)
        curtain.restore()
        XCTAssertFalse(visible.accessibilityElementsHidden)
        XCTAssertTrue(hidden.accessibilityElementsHidden)
        XCTAssertFalse(later.accessibilityElementsHidden)
    }

    func testColdLaunchLocksAndTimeoutIsMonotonic() {
        XCTAssertEqual(AppLockMachine(enabled: false, timeout: .oneMinute).phase, .disabled)
        var machine = AppLockMachine(enabled: true, timeout: .oneMinute)
        XCTAssertEqual(machine.phase, .locked)
        XCTAssertTrue(machine.concealsContent)
        XCTAssertTrue(machine.shouldAutoPrompt(sceneActive: true))
        XCTAssertFalse(machine.shouldAutoPrompt(sceneActive: false))
        XCTAssertTrue(machine.beginAuthentication())
        machine.finishAuthentication(.success)
        XCTAssertEqual(machine.phase, .unlocked)
        XCTAssertFalse(machine.concealsContent)

        machine.didEnterBackground(at: 100)
        XCTAssertEqual(machine.phase, .unlocked)
        machine.didBecomeActive(at: 130)
        XCTAssertEqual(machine.phase, .unlocked, "brief return")
        machine.didEnterBackground(at: 200)
        machine.didBecomeActive(at: 260)
        XCTAssertEqual(machine.phase, .locked, "timeout reached")
        XCTAssertTrue(machine.shouldAutoPrompt(sceneActive: true))

        XCTAssertTrue(machine.beginAuthentication()); machine.finishAuthentication(.success)
        machine.didEnterBackground(at: 500)
        machine.didBecomeActive(at: 400)
        XCTAssertEqual(machine.phase, .locked, "a clock running backwards counts as expired")

        var immediate = AppLockMachine(enabled: true, timeout: .immediately)
        XCTAssertTrue(immediate.beginAuthentication()); immediate.finishAuthentication(.success)
        immediate.didEnterBackground(at: 1)
        XCTAssertEqual(immediate.phase, .locked)
    }

    func testFailuresStayLockedAndPromptsNeverLoop() {
        var machine = AppLockMachine(enabled: true, timeout: .fiveMinutes)
        XCTAssertTrue(machine.beginAuthentication())
        XCTAssertFalse(machine.beginAuthentication(), "one prompt at a time")
        machine.finishAuthentication(.cancelled)
        XCTAssertEqual(machine.phase, .locked)
        XCTAssertEqual(machine.notice, .cancelled)
        XCTAssertFalse(machine.shouldAutoPrompt(sceneActive: true), "no automatic retry after cancel")

        XCTAssertTrue(machine.beginAuthentication()); machine.finishAuthentication(.failed)
        XCTAssertEqual(machine.phase, .locked); XCTAssertEqual(machine.notice, .failed)
        XCTAssertTrue(machine.beginAuthentication()); machine.finishAuthentication(.lockedOut)
        XCTAssertEqual(machine.phase, .lockedOut); XCTAssertTrue(machine.concealsContent)
        XCTAssertTrue(machine.beginAuthentication()); machine.finishAuthentication(.unavailable(.noPasscode))
        XCTAssertEqual(machine.phase, .unavailable(.noPasscode)); XCTAssertTrue(machine.concealsContent)
        XCTAssertTrue(machine.beginAuthentication(), "recovery after a passcode is set")
        machine.finishAuthentication(.success)
        XCTAssertEqual(machine.phase, .unlocked)

        machine.finishAuthentication(.failed)
        XCTAssertEqual(machine.phase, .unlocked, "a stray result without a prompt is ignored")
        machine.didEnterBackground(at: 0); machine.didBecomeActive(at: 10)
        XCTAssertEqual(machine.phase, .unlocked)
    }

    func testPrivacyCurtainCoversInactiveScenesOnlyWhenEnabled() {
        var machine = AppLockMachine(enabled: true, timeout: .fifteenMinutes)
        XCTAssertTrue(machine.showsCurtain(sceneActive: true), "locked")
        XCTAssertTrue(machine.beginAuthentication()); machine.finishAuthentication(.success)
        XCTAssertFalse(machine.showsCurtain(sceneActive: true))
        XCTAssertTrue(machine.showsCurtain(sceneActive: false), "app switcher snapshot")
        machine.disable()
        XCTAssertFalse(machine.showsCurtain(sceneActive: false))
        XCTAssertFalse(machine.concealsContent)
        machine.lock()
        XCTAssertEqual(machine.phase, .disabled, "a disabled lock cannot lock")
    }

    func testLocalAuthenticationErrorsNeverUnlock() {
        XCTAssertEqual(SystemAppLockAuthenticator.map(.userCancel), .cancelled)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.systemCancel), .cancelled)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.appCancel), .cancelled)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.notInteractive), .cancelled)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.authenticationFailed), .failed)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.biometryLockout), .lockedOut)
        XCTAssertEqual(SystemAppLockAuthenticator.map(.passcodeNotSet), .unavailable(.noPasscode))
        XCTAssertEqual(SystemAppLockAuthenticator.map(.biometryNotEnrolled), .unavailable(.notAvailable))
        XCTAssertEqual(SystemAppLockAuthenticator.map(.invalidContext), .failed)
    }

    func testRouteGateHoldsTheLatestRouteUntilUnlock() {
        var gate = AppLockRouteGate<String>()
        XCTAssertEqual(gate.admit("chat/1", concealed: false), "chat/1")
        XCTAssertNil(gate.admit("chat/2", concealed: true))
        XCTAssertNil(gate.admit("chat/3", concealed: true))
        XCTAssertNil(gate.release(concealed: true))
        XCTAssertEqual(gate.release(concealed: false), "chat/3")
        XCTAssertNil(gate.release(concealed: false), "delivered once")
        XCTAssertNil(gate.admit("chat/4", concealed: true))
        gate.discard()
        XCTAssertNil(gate.release(concealed: false))
    }

    // MARK: Lock manager

    @MainActor
    private func makeManager(enabled: Bool, timeout: AppLockTimeout = .oneMinute,
                             authenticator: FakeAuthenticator, clock: @escaping () -> TimeInterval = { 0 }) -> (AppLockManager, UserDefaults) {
        let suite = "p7.lock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(enabled, forKey: AppLockManager.enabledKey)
        defaults.set(timeout.rawValue, forKey: AppLockManager.timeoutKey)
        return (AppLockManager(authenticator: authenticator, defaults: defaults, clock: clock, sceneActive: true), defaults)
    }

    @MainActor
    func testEnablingAndDisablingRequireAuthenticationAndStoreNoSecrets() async {
        let auth = FakeAuthenticator()
        let (manager, defaults) = makeManager(enabled: false, authenticator: auth)
        XCTAssertFalse(manager.concealsContent)

        auth.results = [.cancelled]
        let refused = await manager.enable(timeout: .fiveMinutes)
        XCTAssertEqual(refused, .cancelled)
        XCTAssertFalse(defaults.bool(forKey: AppLockManager.enabledKey))
        XCTAssertFalse(manager.machine.enabled)

        auth.results = [.success]
        let enabled = await manager.enable(timeout: .fiveMinutes)
        XCTAssertEqual(enabled, .success)
        XCTAssertTrue(defaults.bool(forKey: AppLockManager.enabledKey))
        XCTAssertEqual(defaults.integer(forKey: AppLockManager.timeoutKey), 300)
        XCTAssertFalse(manager.concealsContent, "the session that enabled it stays unlocked")

        let lockKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("coco.appLock") }
        XCTAssertEqual(Set(lockKeys), [AppLockManager.enabledKey, AppLockManager.timeoutKey])

        auth.results = [.failed]
        let kept = await manager.disable()
        XCTAssertEqual(kept, .failed)
        XCTAssertTrue(manager.machine.enabled)
        auth.results = [.success]
        let disabled = await manager.disable()
        XCTAssertEqual(disabled, .success)
        XCTAssertFalse(defaults.bool(forKey: AppLockManager.enabledKey))
        XCTAssertEqual(auth.calls, 4)
    }

    @MainActor
    func testColdLaunchForegroundAndUnavailableRecovery() async {
        var now: TimeInterval = 0
        let auth = FakeAuthenticator()
        let (manager, _) = makeManager(enabled: true, timeout: .oneMinute, authenticator: auth, clock: { now })
        XCTAssertTrue(manager.concealsContent, "cold launch is locked")
        XCTAssertTrue(manager.showsCurtain)

        manager.sceneWillResignActive()
        await manager.unlock()
        XCTAssertEqual(auth.calls, 0, "no prompt while the scene is inactive")
        manager.sceneDidBecomeActive()

        auth.results = [.success]
        await manager.unlock()
        XCTAssertFalse(manager.concealsContent)
        XCTAssertFalse(manager.showsCurtain)

        manager.sceneWillResignActive()
        XCTAssertTrue(manager.showsCurtain, "curtain before the app-switcher snapshot")
        manager.sceneDidEnterBackground()
        now = 90
        auth.results = [.cancelled]
        manager.sceneDidBecomeActive()
        XCTAssertTrue(manager.concealsContent, "relocked after the timeout")
        await manager.unlock()
        XCTAssertTrue(manager.concealsContent, "cancel keeps it locked")

        auth.availabilityValue = .unavailable(.noPasscode)
        let callsBefore = auth.calls
        await manager.unlock()
        XCTAssertEqual(manager.machine.phase, .unavailable(.noPasscode))
        XCTAssertTrue(manager.concealsContent, "never auto-unlocks when iOS cannot verify")
        XCTAssertEqual(auth.calls, callsBefore, "no prompt without a passcode")

        auth.availabilityValue = .available(.passcodeOnly)
        auth.results = [.success]
        await manager.unlock()
        XCTAssertFalse(manager.concealsContent, "recovers once a passcode exists")
    }

    @MainActor
    func testNotificationRoutesWaitForUnlock() async {
        let auth = FakeAuthenticator()
        let (manager, _) = makeManager(enabled: true, authenticator: auth)
        var opened: [String] = []
        manager.setRouteHandler { opened.append($0) }
        manager.open(route: "conversation/fixture")
        XCTAssertEqual(opened, [])
        XCTAssertEqual(manager.pendingRoute, "conversation/fixture")
        auth.results = [.failed]
        await manager.unlock()
        XCTAssertEqual(opened, [], "a failed unlock does not navigate")
        auth.results = [.success]
        await manager.unlock()
        XCTAssertEqual(opened, ["conversation/fixture"])
        XCTAssertNil(manager.pendingRoute)
        manager.open(route: "conversation/next")
        XCTAssertEqual(opened, ["conversation/fixture", "conversation/next"], "opens directly while unlocked")
    }
}
