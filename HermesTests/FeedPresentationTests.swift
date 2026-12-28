import XCTest
@testable import Hermes

/// Presentation rules for the editorial stream: a fact prints once,
/// and a generic host artwork yields to the post's subject.
final class FeedPresentationTests: XCTestCase {
    private func post(headline: String, body: String,
                      blocks: [FeedBlock]? = nil,
                      artwork: String? = nil) -> FeedPost {
        var item = FeedPost(id: UUID(), editionID: UUID(), headline: headline,
                            body: body, postedAt: .now, category: .update,
                            sources: [], why: "Because.")
        if blocks != nil || artwork != nil {
            item.hostDetails = FeedHostDetails(
                hostID: "fixture", revision: 1, origin: .source,
                category: .calendar, noveltyKey: "fixture", relevance: 0.5,
                urgency: 0.5, sources: [], attachments: [],
                artwork: artwork, blocks: blocks)
        }
        return item
    }

    func testBodyRestatingHeadlineIsHidden() {
        let item = post(headline: "Pay the premium due 2026-12-24",
                        body: "Pay the premium.")
        XCTAssertNil(item.visibleBody)
    }

    func testBodyWithLabelPrefixRestatingHeadlineIsHidden() {
        let item = post(
            headline: "Dentist bill: instalment 1 of 5, 43,51 euro on due 2026-12-25",
            body: "Appointment: Dentist bill: instalment 1 of 5, 43,51 euro on 2026-12-25.")
        XCTAssertNil(item.visibleBody)
    }

    func testBodyAddingDetailStays() {
        let item = post(headline: "Workshop planning session",
                        body: "The organizer confirmed a planning session in Room 4. Bring the revised outline.")
        XCTAssertNotNil(item.visibleBody)
    }

    func testDuplicateCardWithoutRowsIsHidden() {
        let item = post(headline: "Pay the premium due 2026-12-24",
                        body: "Something new.",
                        blocks: [FeedBlock(kind: "calendar",
                                           title: "Pay the premium",
                                           subtitle: "2026-12-24")])
        XCTAssertTrue(item.visibleBlocks.isEmpty)
    }

    func testCardWithRowsStays() {
        let item = post(headline: "Apply for the coordinator role",
                        body: "Something new.",
                        blocks: [FeedBlock(kind: "job", title: "Coordinator",
                                           rows: [FeedBlockRow(label: "Place",
                                                               value: "Exampletown")])])
        XCTAssertEqual(item.visibleBlocks.count, 1)
    }

    func testGenericCalendarArtworkYieldsToSubject() {
        let item = post(headline: "Dentist bill due Friday",
                        body: "Instalment one.", artwork: "calendar")
        XCTAssertEqual(item.artworkID, "tooth")
    }

    func testSpecificHostArtworkWins() {
        let item = post(headline: "Dentist bill due Friday",
                        body: "Instalment one.", artwork: "briefcase")
        XCTAssertEqual(item.artworkID, "briefcase")
    }

    func testIconFamilySubjectsResolve() {
        // Every canonical family object and alias resolves to itself
        // or a canonical object; nothing falls to a blank.
        for id in FeedArtwork.known {
            let canonical = FeedArtwork.canonical(id)
            XCTAssertTrue(FeedArtwork.known.contains(canonical), id)
            XCTAssertEqual(FeedArtwork.canonical(canonical), canonical, id)
        }
        XCTAssertEqual(FeedArtwork.canonical("creative"), "palette")
        XCTAssertEqual(FeedArtwork.canonical("research"), "globe")
        XCTAssertEqual(post(headline: "Xcode release notes",
                            body: "Swift changes.").artworkID, "code")
        XCTAssertEqual(post(headline: "Night of Light at the Domkerk",
                            body: "Church doors open late.").artworkID, "church")
        XCTAssertEqual(post(headline: "Battery prices fall",
                            body: "Electricity storage.").artworkID, "battery")
    }

    func testNoArtworkFallsBackToSubjectThenCategory() {
        XCTAssertEqual(post(headline: "Rent payment due",
                            body: "By Friday.").artworkID, "money")
        XCTAssertEqual(post(headline: "Workshop planning session",
                            body: "Bring the outline.").artworkID, "newspaper")
    }
}
