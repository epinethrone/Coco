import XCTest
@testable import Hermes

/// Reproduces the exact page shape the host serves to the phone after a
/// fresh enrollment: an advancing delta with no deliverable posts (the only
/// published post has offline_display_allowed=false) and no generation status
/// entity, so the projection status is .waiting.
final class FeedEmptyPageReproTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func owner() throws -> FeedOwner {
        try XCTUnwrap(FeedOwner(StoredHermesServer(address: "https://a.example.ts.net",
            username: "someone", password: "", installID: "fixture-a", version: nil, profile: "default")))
    }

    func testAdvancingEmptyDeltaWithWaitingStatusAppliesToFreshSnapshot() throws {
        let owner = try owner()
        var snapshot = FeedSnapshot(owner: owner)
        let status = FeedHostStatus(phase: .waiting, nextRun: nil, lastEdition: nil)
        let page = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                baseWatermark: 0, watermark: 4, requestedCursor: nil, nextCursor: nil,
                                editions: [], posts: [], revokedSourceIDs: [], removedPostIDs: [],
                                status: status, leaseSeconds: 900)
        XCTAssertNoThrow(try FeedHostProjection.apply(page, to: &snapshot, receivedAt: now))
        XCTAssertEqual(snapshot.hostSync?.watermark, 4)
        XCTAssertEqual(snapshot.hostSync?.status.phase, .waiting)
        XCTAssertTrue(snapshot.posts.isEmpty)
    }

    func testSecondDeltaAfterWaitingStatusApplies() throws {
        let owner = try owner()
        var snapshot = FeedSnapshot(owner: owner)
        let status = FeedHostStatus(phase: .waiting, nextRun: nil, lastEdition: nil)
        let first = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                 baseWatermark: 0, watermark: 4, requestedCursor: nil, nextCursor: nil,
                                 editions: [], posts: [], revokedSourceIDs: [], removedPostIDs: [],
                                 status: status, leaseSeconds: 900)
        try FeedHostProjection.apply(first, to: &snapshot, receivedAt: now)
        let second = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                  baseWatermark: 4, watermark: 4, requestedCursor: nil, nextCursor: nil,
                                  editions: [], posts: [], revokedSourceIDs: [], removedPostIDs: [],
                                  status: status, leaseSeconds: 900)
        XCTAssertNoThrow(try FeedHostProjection.apply(second, to: &snapshot, receivedAt: now.addingTimeInterval(30)))
        XCTAssertEqual(snapshot.hostSync?.watermark, 4)
    }
}
