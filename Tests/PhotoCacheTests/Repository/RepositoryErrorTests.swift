import SynologyAPI
import XCTest
@testable import PhotoCache

final class RepositoryErrorTests: XCTestCase {
    func testNormalizationKeepsTypedCasesAndWrapsServerErrors() {
        XCTAssertEqual(RepositoryError(RepositoryError.busy("Busy")), .busy("Busy"))
        XCTAssertEqual(RepositoryError(SynologyAPIError.api(119)), .server(.api(119)))
        XCTAssertEqual(RepositoryError(MetadataAdmissionError.superseded), .stale(MetadataAdmissionError.superseded.localizedDescription))
        if case .unexpected = RepositoryError(TestFailure("Broken")) {} else { XCTFail("Unknown errors are unexpected") }
    }

    func testOnlyMalformedResponsesUnconfirmedWritesAndInvariantsAreUnexpected() {
        XCTAssertFalse(RepositoryError.server(.transport("offline")).isUnexpected)
        XCTAssertFalse(RepositoryError.server(.api(119)).isUnexpected)
        XCTAssertFalse(RepositoryError.server(.api(801)).isUnexpected)
        XCTAssertFalse(RepositoryError.busy("Busy").isUnexpected)
        XCTAssertFalse(RepositoryError.stale("Changed").isUnexpected)
        XCTAssertTrue(RepositoryError.server(.invalidResponse).isUnexpected)
        XCTAssertTrue(RepositoryError.server(.api(9999)).isUnexpected)
        XCTAssertTrue(RepositoryError.unconfirmed("Maybe").isUnexpected)
        XCTAssertTrue(RepositoryError.unexpected("Bug").isUnexpected)
    }

    /// A page failure names the original error's case and the page, never a name or server text.
    func testPageFailureSummaryNamesCaseAndPageWithoutNames() throws {
        let section = TimelineSection(offset: 0, limit: 2, list: [TimelineDay(year: 2024, month: 1, day: 2, itemCount: 2)])
        let collection = PhotoCollectionDescriptor.album(42)
        let context = "\(MetadataLog.page(section, collection: collection)) priority=visible"
        let summary = RepositoryError.failureSummary(CollectionCatalogError.invalidCoverage, operation: "Page", context: context)
        XCTAssertEqual(summary, "Page failed kind=unexpected cause=CollectionCatalogError.invalidCoverage collection=album:42 day=2024-01-02 offset=0 count=2 priority=visible")
        let server = RepositoryError.failureSummary(SynologyAPIError.transport("GET https://nas.example/x?_sid=SID Trip to Porto.jpg"),
                                                    operation: "Page", context: context)
        XCTAssertTrue(server.hasPrefix("Page failed kind=server detail=RepositoryError.server(SynologyAPIError.transport"), server)
        for secret in ["SID", "Porto", "nas.example"] { XCTAssertFalse(server.contains(secret), server) }
        XCTAssertEqual(RepositoryError.failureSummary(MetadataAdmissionError.superseded, operation: "Page", context: nil),
                       "Page failed kind=stale cause=MetadataAdmissionError.superseded")
        let recovery = MetadataMembershipReadFailure(revision: 7, cause: CollectionCatalogError.invalidCoverage)
        XCTAssertEqual(recovery.logSummary, "MetadataMembershipReadFailure(revision: 7, cause: CollectionCatalogError.invalidCoverage)")
    }

    func testMetadataLogDescribesDayRanges() throws {
        let days = try [CaptureDay(year: 2024, month: 1, day: 1), CaptureDay(year: 2024, month: 1, day: 3), CaptureDay(year: 2024, month: 1, day: 1)]
        XCTAssertEqual(MetadataLog.days(days), "days=2024-01-03...2024-01-01 (2)")
        XCTAssertEqual(MetadataLog.days(days.prefix(1)), "days=2024-01-01")
        XCTAssertEqual(MetadataLog.days([CaptureDay]()), "days=none")
    }
}
