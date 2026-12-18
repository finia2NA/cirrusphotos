import MapKit
import SwiftUI
import SynologyAPI
import TimelineCore
import XCTest
@testable import CirrusPhotosApp
@testable import PhotoCache

@MainActor
final class MapBrowserModelTests: XCTestCase {
    private func publish(_ coordinates: [(latitude: Double, longitude: Double)], to model: MapBrowserModel) {
        let records = coordinates.enumerated().map { offset, value in
            PhotoLocationRecord(id: Int64(offset + 1), time: Int64(offset),
                                coordinate: PhotoCoordinate(latitude: value.latitude, longitude: value.longitude), thumbnail: nil)
        }
        model.receive(.completed(LocationIndexValue(records: records, revision: LocationIndexRevision(1, space: .personal)),
                                 verified: true))
    }

    func testEmptyProjectionSupersedesADelayedRecluster() async throws {
        let model = MapBrowserModel()
        publish([(10, 10), (40, 60)], to: model)
        await model.reclusterTask?.value
        XCTAssertEqual(model.groups.count, 2)
        model.viewSizeChanged(to: CGSize(width: 900, height: 700))
        let delayed = try XCTUnwrap(model.reclusterTask)
        publish([], to: model)
        XCTAssertTrue(model.groups.isEmpty)
        await delayed.value
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertEqual(model.locatedCount, 0)
    }

    private func initialRegion(_ longitudes: [Double]) throws -> MKCoordinateRegion {
        let model = MapBrowserModel()
        publish(longitudes.map { (10, $0) }, to: model)
        return try XCTUnwrap(model.camera.region)
    }

    func testInitialCameraFitsTheShorterWayAroundTheDateLine() throws {
        let close = try initialRegion([179.99, -179.99])
        XCTAssertEqual(abs(close.center.longitude), 180, accuracy: 0.001)
        XCTAssertEqual(close.span.longitudeDelta, 0.024, accuracy: 0.001)
        let wide = try initialRegion([-170, 160, 175])
        XCTAssertEqual(wide.center.longitude, 175, accuracy: 0.001)
        XCTAssertEqual(wide.span.longitudeDelta, 36, accuracy: 0.001)
    }

    func testInitialCameraFitsOrdinaryAndWorldwideRecords() throws {
        let ordinary = try initialRegion([10, 20])
        XCTAssertEqual(ordinary.center.longitude, 15, accuracy: 0.001)
        XCTAssertEqual(ordinary.span.longitudeDelta, 12, accuracy: 0.001)
        XCTAssertEqual(try initialRegion([10]).span.longitudeDelta, 0.01, accuracy: 0.0001)
        XCTAssertEqual(try initialRegion([-180, -120, -60, 0, 60, 120]).span.longitudeDelta, 360, accuracy: 0.001)
    }
}
