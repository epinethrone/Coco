import XCTest
@testable import Hermes

final class LibraryUsageTests: XCTestCase {
    func testLibraryDoesNotTreatHostErrorAsEmptyFolder() throws {
        XCTAssertThrowsError(try LibraryPayload.rows(Data(#"{"entries":[],"error":"EACCES"}"#.utf8)))
        XCTAssertTrue(try LibraryPayload.rows(Data(#"{"entries":[]}"#.utf8)).isEmpty)
        XCTAssertThrowsError(try LibraryPayload.rows(Data(#"{"entries":[{"name":"bad"}]}"#.utf8)))
    }

    func testLibraryUsesHostDirectoryFlagAndDeduplicatesPaths() throws {
        let data = Data(#"{"entries":[{"path":"/workspace/docs","name":"docs","isDirectory":true},{"path":"/workspace/a.md","name":"a.md","isDirectory":false},{"path":"/workspace/a.md","name":"a.md","isDirectory":false}]}"#.utf8)
        let rows = try LibraryPayload.rows(data)
        XCTAssertEqual(rows.map(\.path), ["/workspace/docs", "/workspace/a.md"])
        XCTAssertTrue(rows[0].isDirectory)
        XCTAssertFalse(rows[1].isDirectory)
    }

    func testFilePreviewRejectsBinaryAndMalformedPayloads() throws {
        XCTAssertEqual(try LibraryPayload.text(Data(#"{"binary":false,"text":"hello"}"#.utf8)), "hello")
        XCTAssertThrowsError(try LibraryPayload.text(Data(#"{"binary":true,"text":"not text"}"#.utf8)))
        XCTAssertThrowsError(try LibraryPayload.text(Data(#"{"text":"missing flag"}"#.utf8)))
    }

    func testLibrarySearchAndSortStayInsideSuppliedFolder() {
        let rows = [
            HermesFileRow(path: "/work/z", name: "z", isDirectory: true, size: nil),
            HermesFileRow(path: "/work/B.txt", name: "B.txt", isDirectory: false, size: 2),
            HermesFileRow(path: "/work/a.txt", name: "a.txt", isDirectory: false, size: 1)
        ]
        XCTAssertEqual(LibraryPayload.visibleRows(rows, query: "", ascending: true).map(\.name),
                       ["z", "a.txt", "B.txt"])
        XCTAssertEqual(LibraryPayload.visibleRows(rows, query: "", ascending: false).map(\.name),
                       ["z", "B.txt", "a.txt"])
        XCTAssertEqual(LibraryPayload.visibleRows(rows, query: " A.TXT ", ascending: true).map(\.path),
                       ["/work/a.txt"])
        XCTAssertTrue(LibraryPayload.visibleRows(rows, query: "missing", ascending: true).isEmpty)
    }

    func testLibraryReportsHostAndLocalPreviewTruncation() throws {
        let partial = try LibraryPayload.textPreview(Data(#"{"binary":false,"text":"hello","truncated":true}"#.utf8))
        XCTAssertEqual(partial.text, "hello")
        XCTAssertTrue(partial.isPartial)
        XCTAssertFalse(try LibraryPayload.textPreview(Data(#"{"binary":false,"text":"hello","truncated":false}"#.utf8)).isPartial)
        let long = String(repeating: "a", count: LibraryPayload.previewCharacterLimit + 1)
        let data = try JSONSerialization.data(withJSONObject: ["binary": false, "text": long])
        let preview = try LibraryPayload.textPreview(data)
        XCTAssertEqual(preview.text.count, LibraryPayload.previewCharacterLimit)
        XCTAssertTrue(preview.isPartial)
    }

    func testLibraryImagePayloadRejectsExternalAndUnsupportedMedia() throws {
        XCTAssertTrue(LibraryPayload.isImage("photo.HEIC"))
        XCTAssertFalse(LibraryPayload.isImage("document.svg"))
        XCTAssertFalse(LibraryPayload.isImage("document.pdf"))
        XCTAssertEqual(try LibraryPayload.imageBytes(Data(#"{"dataUrl":"data:image/png;base64,AA=="}"#.utf8)), Data([0]))
        for invalid in [
            #"{"dataUrl":"https://example.test/a.png"}"#,
            #"{"dataUrl":"data:text/html;base64,AA=="}"#,
            #"{"dataUrl":"data:image/svg+xml;base64,AA=="}"#,
            #"{"dataUrl":"data:image/png;base64,!!"}"#,
            #"{"dataUrl":"data:image/png;base64,"}"#
        ] { XCTAssertThrowsError(try LibraryPayload.imageBytes(Data(invalid.utf8))) }
    }

    func testLibraryDocumentKindsExcludeActiveAndUnknownFormats() {
        XCTAssertEqual(LibraryPayload.DocumentKind.identify("Report.PDF"), .pdf)
        XCTAssertEqual(LibraryPayload.DocumentKind.identify("Plan.docx"), .docx)
        XCTAssertEqual(LibraryPayload.DocumentKind.identify("Budget.xlsx"), .xlsx)
        XCTAssertEqual(LibraryPayload.DocumentKind.identify("Slides.pptx"), .pptx)
        for name in ["page.html", "image.svg", "macro.docm", "macro.xlsm", "macro.pptm", "file.zip", "legacy.doc"] {
            XCTAssertNil(LibraryPayload.DocumentKind.identify(name))
        }
    }

    func testLibraryDocumentPayloadRequiresMatchingEnvelopeAndSignature() throws {
        func payload(_ mime: String, _ bytes: Data) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["dataUrl": "data:" + mime + ";base64," + bytes.base64EncodedString()])
        }
        let pdf = Data("%PDF-1.7".utf8)
        XCTAssertEqual(try LibraryPayload.documentBytes(payload("application/pdf", pdf), kind: .pdf), pdf)
        let zip = Data([0x50, 0x4b, 0x03, 0x04])
        let docx = LibraryPayload.DocumentKind.docx.mimeType
        XCTAssertEqual(try LibraryPayload.documentBytes(payload(docx, zip), kind: .docx), zip)
        XCTAssertThrowsError(try LibraryPayload.documentBytes(payload(docx, pdf), kind: .docx))
        XCTAssertThrowsError(try LibraryPayload.documentBytes(payload("application/pdf", zip), kind: .pdf))
        XCTAssertThrowsError(try LibraryPayload.documentBytes(payload("application/octet-stream", pdf), kind: .pdf))
        XCTAssertThrowsError(try LibraryPayload.documentBytes(Data(#"{"dataUrl":"https://example.test/a.pdf"}"#.utf8), kind: .pdf))
        XCTAssertThrowsError(try LibraryPayload.documentBytes(Data(#"{"dataUrl":"data:application/pdf;base64,!!"}"#.utf8), kind: .pdf))
    }

    func testLibraryDocumentByteLimitRejectsOversizeContent() throws {
        var bytes = Data("%PDF-".utf8)
        bytes.append(Data(repeating: 0, count: LibraryPayload.documentByteLimit))
        let data = try JSONSerialization.data(withJSONObject: ["dataUrl": "data:application/pdf;base64," + bytes.base64EncodedString()])
        XCTAssertThrowsError(try LibraryPayload.documentBytes(data, kind: .pdf)) {
            XCTAssertEqual($0 as? LibraryReadError, .tooLarge)
        }
    }

    func testLibraryExportNamesCannotEscapeTemporaryDirectory() throws {
        XCTAssertEqual(try LibraryPayload.exportName("My report.pdf"), "My report.pdf")
        XCTAssertEqual(try LibraryPayload.exportName("ڕاپۆرت.docx"), "ڕاپۆرت.docx")
        for bad in ["", ".", "..", "../report.pdf", "/tmp/file", "a\\\\b", "bad\nname", String(repeating: "a", count: 241)] {
            XCTAssertThrowsError(try LibraryPayload.exportName(bad))
        }
    }

    func testLibraryExportRequiresCompleteAttachmentResponse() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/api/fs/download"))
        func response(_ status: Int = 200, _ headers: [String: String]) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                          httpVersion: "HTTP/1.1", headerFields: headers))
        }
        let data = Data([1, 2, 3])
        let headers = ["Content-Disposition": "attachment; filename=sample.bin", "Content-Length": "3"]
        XCTAssertNoThrow(try LibraryPayload.checkExport(data, response: response(200, headers)))
        XCTAssertNoThrow(try LibraryPayload.checkExport(Data(), response: response(200, [
            "Content-Disposition": "attachment", "Content-Length": "0"])))
        XCTAssertThrowsError(try LibraryPayload.checkExport(data, response: response(206, headers)))
        XCTAssertThrowsError(try LibraryPayload.checkExport(data, response: response(200, [
            "Content-Disposition": "inline", "Content-Length": "3"])))
        XCTAssertThrowsError(try LibraryPayload.checkExport(data, response: response(200, [
            "Content-Disposition": "attachment", "Content-Length": "4"])))
        XCTAssertThrowsError(try LibraryPayload.checkExport(data, response: response(200, [
            "Content-Disposition": "attachment", "Content-Range": "bytes 0-2/5"])))
        XCTAssertThrowsError(try LibraryPayload.checkExport(data, response: response(200, [:])))
    }

    func testLibraryExportPreservesOriginalBytesAndCleansUp() throws {
        let data = Data([0, 0xFF, 0x41])
        var local: LibraryDocumentFile? = try LibraryDocumentFile(bytes: data, filename: "Original.bin")
        let url = try XCTUnwrap(local?.url)
        XCTAssertEqual(url.lastPathComponent, "Original.bin")
        XCTAssertEqual(try Data(contentsOf: url), data)
        local = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testLibraryMediaOnlyIndexesExplicitSafeDeliveryLines() {
        let fence = String(repeating: String(UnicodeScalar(96)!), count: 3)
        let text = """
        Read /work/private.pdf
        MEDIA: /work/Report one.pdf
        MEDIA: '/work/Photo.png'
        MEDIA: /work/Report one.pdf
        MEDIA: https://example.test/remote.png
        MEDIA: /work/../other.pdf
        MEDIA: //another-host/file.png
        MEDIA: /work/.env
        \(fence)
        MEDIA: /work/example.pdf
        \(fence)
        """
        XCTAssertEqual(LibraryArtifactPolicy.deliveredPaths(text), ["/work/Report one.pdf", "/work/Photo.png"])
    }

    @MainActor func testLibraryMediaRejectsForeignTranscriptAndNonAssistantRows() throws {
        let session = FeedContextSession(id: "chat1", title: "Work", lastActive: nil)
        let rows: [[String: Any]] = [
            ["role": "user", "content": "MEDIA: /work/input.pdf", "row_id": 1],
            ["role": "tool", "content": "MEDIA: /work/tool.pdf", "row_id": 2],
            ["role": "assistant", "content": "MEDIA: /work/out.pdf", "row_id": 3]
        ]
        func payload(_ id: String, _ profile: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["session_id": id, "profile": profile, "messages": rows])
        }
        let found = try LibraryArtifactPolicy.records(payload("chat1", "default"), session: session, profile: "default")
        XCTAssertEqual(found.map(\.path), ["/work/out.pdf"])
        XCTAssertEqual(found.first?.messageID, "row-3")
        XCTAssertThrowsError(try LibraryArtifactPolicy.records(payload("chat2", "default"), session: session, profile: "default"))
        XCTAssertThrowsError(try LibraryArtifactPolicy.records(payload("chat1", "other"), session: session, profile: "default"))
    }

    func testLibraryMediaIdentityKeepsOriginalConversationAndLatestDelivery() {
        let old = LibraryArtifact(sessionID: "one", messageID: "1", sessionTitle: "One",
            path: "/work/out.pdf", name: "out.pdf", timestamp: Date(timeIntervalSince1970: 1))
        let newer = LibraryArtifact(sessionID: "one", messageID: "2", sessionTitle: "One",
            path: old.path, name: old.name, timestamp: Date(timeIntervalSince1970: 2))
        let other = LibraryArtifact(sessionID: "two", messageID: "3", sessionTitle: "Two",
            path: old.path, name: old.name, timestamp: nil)
        XCTAssertEqual(LibraryArtifactPolicy.ordered([old, other, newer]), [newer, other])
        XCTAssertFalse(old.sameReference(as: newer))
        XCTAssertFalse(old.sameReference(as: other))
    }

    func testLibraryThumbnailSelectionIsBoundedAndImagesOnly() {
        let items = (0..<25).map { i in
            LibraryArtifact(sessionID: "one", messageID: String(i), sessionTitle: "Chat",
                path: "/workspace/\(i).png", name: "\(i).png",
                timestamp: Date(timeIntervalSince1970: Double(i)))
        }
        let document = LibraryArtifact(sessionID: "one", messageID: "doc", sessionTitle: "Chat",
            path: "/workspace/report.pdf", name: "report.pdf", timestamp: .distantFuture)
        let selected = LibraryArtifactPolicy.thumbnailCandidates(items + [document, items[24]])
        XCTAssertEqual(selected.count, LibraryArtifactPolicy.maxThumbnails)
        XCTAssertTrue(selected.allSatisfy(\.isImage))
        XCTAssertEqual(selected.first?.name, "24.png")
        XCTAssertEqual(Set(selected.map(\.id)).count, selected.count)
    }

    func testUsageDecodesActualHostKeysAndKeepsMissingCostsUnknown() throws {
        let data = Data(#"{"totals":{"total_input":42,"total_output":9,"total_api_calls":2,"total_sessions":1},"by_model":[{"model":"example","input_tokens":42,"output_tokens":9}]}"#.utf8)
        let result = try JSONDecoder().decode(UsageSnapshot.self, from: data)
        XCTAssertEqual(result.totals.total_input, 42)
        XCTAssertEqual(result.totals.total_output, 9)
        XCTAssertEqual(result.by_model.first?.model, "example")
        XCTAssertNil(result.totals.total_estimated_cost)
        XCTAssertFalse(result.totalRows.contains { $0.label == "Estimated cost" })
        XCTAssertThrowsError(try JSONDecoder().decode(UsageSnapshot.self, from: Data(#"{"totals":{},"by_model":[]}"#.utf8)))
    }

    func testUsageDistinguishesRealZeroFromMissingData() throws {
        let data = Data(#"{"totals":{"total_input":0,"total_output":0,"total_api_calls":0,"total_sessions":0,"total_estimated_cost":0},"by_model":[]}"#.utf8)
        let result = try JSONDecoder().decode(UsageSnapshot.self, from: data)
        XCTAssertEqual(result.totals.total_estimated_cost, 0)
        XCTAssertTrue(result.by_model.isEmpty)
    }

    #if DEBUG
    @MainActor
    func testScopeInvalidatesForSameNamedProfileOnDifferentServerAndReauthentication() throws {
        let connection = HermesConnection(loadSavedServer: false)
        var record = StoredHermesServer(address: "https://first.example", username: "test", password: "", installID: "one", version: nil, profile: "default")
        connection.configureForOutboxTest(record, connected: true)
        let first = try XCTUnwrap(CocoSettingsScope(connection))
        XCTAssertTrue(first.isCurrent(connection))
        record.address = "https://second.example"
        connection.configureForOutboxTest(record, connected: true)
        XCTAssertFalse(first.isCurrent(connection))
        let second = try XCTUnwrap(CocoSettingsScope(connection))
        record.profile = "other"
        connection.configureForOutboxTest(record, connected: true)
        XCTAssertFalse(second.isCurrent(connection))
        let third = try XCTUnwrap(CocoSettingsScope(connection))
        connection.configureForOutboxTest(record, connected: true)
        XCTAssertFalse(third.isCurrent(connection))
        connection.configureForOutboxTest(record, connected: false)
        XCTAssertNil(CocoSettingsScope(connection))
    }
    #endif
}
