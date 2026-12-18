import Foundation
import SynologyAPI
import XCTest
@testable import CirrusPhotosApp

@MainActor
final class NavigationModelTests: XCTestCase {
    func testNestedCollectionsRestoreIndependentlyInEachSpace() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        for space in PhotoSpace.allCases {
            store.selectedSpace = space
            let id: Int64 = space == .personal ? 1 : 2
            store.openedIndexEntries[.person] = id; store.openedIndexEntries[.subject] = id; store.openedIndexEntries[.tag] = id
            store.showsFolders = true; store.folderPath = [id]
        }
        let reopened = NavigationModel(defaults: defaults, key: "state")
        for space in PhotoSpace.allCases {
            reopened.selectedSpace = space
            let id: Int64 = space == .personal ? 1 : 2
            XCTAssertEqual(reopened.openedIndexEntries[.person], id)
            XCTAssertEqual(reopened.openedIndexEntries[.subject], id)
            XCTAssertEqual(reopened.openedIndexEntries[.tag], id)
            XCTAssertEqual(reopened.folderPath, [id])
        }
    }

    func testFolderModeAndEntriesStayWithinTheirSpace() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        store.showsFolders = true; store.folderPath = [1]
        store.openedIndexEntries[.person] = 4
        store.selectedSpace = .shared
        store.showsFolders = false; store.folderPath = [2]
        store.openedIndexEntries[.person] = 5
        store.selectedSpace = .personal
        XCTAssertTrue(store.showsFolders)
        XCTAssertEqual(store.folderPath, [1])
        XCTAssertEqual(store.openedIndexEntries[.person], 4)
        store.selectedSpace = .shared
        XCTAssertFalse(store.showsFolders)
        XCTAssertEqual(store.openedIndexEntries[.person], 5)
        XCTAssertEqual(store.folderPath, [2])
    }

    func testEachAccountRestoresItsOwnNavigation() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        func open(_ namespace: String) -> NavigationModel {
            NavigationModel(defaults: defaults, key: NavigationModel.defaultsKey(namespace: namespace))
        }
        let anchor = PhotoTimelineRestorationAnchor(itemID: 92, dayID: "2024-04-03", sectionOffsetHint: nil,
                                                    localOffset: 0, sectionFraction: 0)
        let first = open("a")
        first.folderPath = [10, 11]; first.openedAlbum = .album(54)
        first.setTimelineAnchor(anchor, for: .album(54))
        let second = open("b")
        XCTAssertNil(second.openedAlbum)
        XCTAssertNil(second.timelineAnchor(for: .album(54)))
        XCTAssertTrue(second.folderPath.isEmpty)
        second.folderPath = [30]
        let reopened = open("a")
        XCTAssertEqual(reopened.folderPath, [10, 11])
        XCTAssertEqual(reopened.openedAlbum, .album(54))
        XCTAssertEqual(reopened.timelineAnchor(for: .album(54)), anchor)
    }

    func testResetToRootClearsOnlyTheDestinationsNestedLevel() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        store.openedAlbum = .album(7)
        store.showsFolders = true; store.folderPath = [1, 2]
        store.openedIndexEntries = [.person: 3, .subject: 4, .tag: 5, .place: 6]
        store.selectedSpace = .shared
        store.openedIndexEntries[.person] = 8
        store.selectedSpace = .personal

        XCTAssertTrue(store.resetToRoot(.people))
        XCTAssertEqual(store.openedIndexEntries, [.subject: 4, .tag: 5, .place: 6])
        XCTAssertTrue(store.resetToRoot(.places))
        XCTAssertEqual(store.openedIndexEntries, [.subject: 4, .tag: 5])
        XCTAssertFalse(store.resetToRoot(.people))
        XCTAssertTrue(store.resetToRoot(.personalLibrary))
        XCTAssertTrue(store.showsFolders)
        XCTAssertEqual(store.folderPath, [])
        XCTAssertFalse(store.resetToRoot(.personalLibrary))
        XCTAssertFalse(store.resetToRoot(.favorites))
        XCTAssertFalse(store.resetToRoot(.map))
        XCTAssertEqual(store.openedAlbum, .album(7))
        XCTAssertTrue(store.resetToRoot(.albums))
        XCTAssertNil(store.openedAlbum)
        XCTAssertFalse(store.resetToRoot(.albums))

        let reopened = NavigationModel(defaults: defaults, key: "state")
        XCTAssertNil(reopened.openedAlbum)
        XCTAssertEqual(reopened.openedIndexEntries[.subject], 4)
        XCTAssertNil(reopened.openedIndexEntries[.person])
        XCTAssertEqual(reopened.folderPath, [])
        reopened.selectedSpace = .shared
        XCTAssertEqual(reopened.openedIndexEntries[.person], 8)
    }

    func testResetToRootWithoutFolderModeKeepsTheFolderPath() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        store.folderPath = [1]
        XCTAssertFalse(store.resetToRoot(.personalLibrary))
        XCTAssertEqual(store.folderPath, [1])
    }

    private func defaults() -> (UserDefaults, String) {
        let suite = "NavigationModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testDestinationOpenedAlbumAndIndependentTimelineAnchorsRoundTrip() throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        let personal = PhotoTimelineRestorationAnchor(itemID: 41, dayID: "2024-10-13",
                                                      sectionOffsetHint: 300, localOffset: 17,
                                                      sectionFraction: 0.4)
        let favorites = PhotoTimelineRestorationAnchor(itemID: 92, dayID: "2023-05-02",
                                                       sectionOffsetHint: 700, localOffset: 3,
                                                       sectionFraction: 0.1)
        let album = PhotoTimelineRestorationAnchor(itemID: 7, dayID: "2022-01-09",
                                                   sectionOffsetHint: 12, localOffset: 0,
                                                   sectionFraction: 0.0)

        let writer = NavigationModel(defaults: defaults, key: key)
        writer.setTimelineAnchor(personal, for: .library(.personal))
        writer.setTimelineAnchor(favorites, for: .favorites(.personal))
        writer.setTimelineAnchor(album, for: .album(54))
        writer.sidebarSelection = .destination(.albums)
        writer.openedAlbum = .album(54)
        writer.sidebarSelection = .album(.album(54))

        let reader = NavigationModel(defaults: defaults, key: key)
        XCTAssertEqual(reader.selectedDestination, .albums)
        XCTAssertEqual(reader.openedAlbum, .album(54))
        XCTAssertEqual(reader.sidebarSelection, .album(.album(54)))
        XCTAssertEqual(reader.timelineAnchor(for: .library(.personal)), personal)
        XCTAssertEqual(reader.timelineAnchor(for: .favorites(.personal)), favorites)
        XCTAssertEqual(reader.timelineAnchor(for: .album(54)), album)
    }

    func testSpaceSelectionAndIndependentAnchorsRoundTrip() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        let shared = PhotoTimelineRestorationAnchor(itemID: 41, dayID: "2024-10-13", sectionOffsetHint: nil, localOffset: 0, sectionFraction: 0)
        store.selectedSpace = .shared
        store.setTimelineAnchor(shared, for: .library(.shared))
        store.sidebarSelection = .album(.album(54))
        store.openedAlbum = .album(54)
        let restored = NavigationModel(defaults: defaults, key: "state")
        XCTAssertEqual(restored.selectedSpace, .shared)
        XCTAssertEqual(restored.openedAlbum, .album(54))
        XCTAssertEqual(restored.timelineAnchor(for: .library(.shared)), shared)
        XCTAssertNil(restored.timelineAnchor(for: .library(.personal)))
    }

    func testFolderModeAndPathRoundTrip() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NavigationModel(defaults: defaults, key: "state")
        store.showsFolders = true; store.folderPath = [2, 8]
        let restored = NavigationModel(defaults: defaults, key: "state")
        XCTAssertTrue(restored.showsFolders)
        XCTAssertEqual(restored.folderPath, [2, 8])
    }

    func testAlbumAnchorIsIsolatedPerAlbum() throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        let album = PhotoTimelineRestorationAnchor(itemID: 7, dayID: "2022-01-09",
                                                   sectionOffsetHint: nil, localOffset: 1,
                                                   sectionFraction: 0.5)
        let store = NavigationModel(defaults: defaults, key: key)
        store.setTimelineAnchor(album, for: .album(54))
        XCTAssertEqual(store.timelineAnchor(for: .album(54)), album)
        XCTAssertNil(store.timelineAnchor(for: .album(55)))
    }

    func testOpeningThenClosingAlbumPersists() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        let store = NavigationModel(defaults: defaults, key: key)
        store.openedAlbum = .album(11)
        XCTAssertEqual(NavigationModel(defaults: defaults, key: key).openedAlbum, .album(11))
        store.openedAlbum = nil
        XCTAssertNil(NavigationModel(defaults: defaults, key: key).openedAlbum)
    }

    func testMissingOpenedAlbumClearsOnlyAfterVerifiedList() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        let store = NavigationModel(defaults: defaults, key: key)
        store.openedAlbum = .album(11)
        store.sidebarSelection = .album(.album(11))
        let other = AlbumSummary(id: 12, name: "Other", itemCount: 1)

        XCTAssertFalse(store.clearOpenedAlbumIfMissing(in: [other], verified: false))
        XCTAssertEqual(store.openedAlbum, .album(11))
        XCTAssertTrue(store.clearOpenedAlbumIfMissing(in: [other], verified: true))
        XCTAssertNil(store.openedAlbum)
        XCTAssertEqual(store.sidebarSelection, .destination(.albums))
        XCTAssertNil(NavigationModel(defaults: defaults, key: key).openedAlbum)
    }

    func testMapDestinationRoundTripsWithoutPersistentFilterState() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        let store = NavigationModel(defaults: defaults, key: key)

        store.sidebarSelection = .destination(.map)

        let restored = NavigationModel(defaults: defaults, key: key)
        XCTAssertEqual(restored.selectedDestination, .map)
        XCTAssertNil(restored.openedAlbum)
        XCTAssertEqual(restored.state.anchors, [:])
    }

    func testOldVersionIsDiscardedCompletely() {
        assertInvalidPayloadFallsBack(#"{"version":3,"selectedDestination":"favorites"}"#)
    }

    func testFutureVersionIsDiscardedCompletely() {
        assertInvalidPayloadFallsBack(#"{"version":5,"sidebarSelection":"favorites"}"#)
    }

    func testCorruptPayloadIsDiscardedCompletely() {
        assertInvalidPayloadFallsBack(#"{"version":4,"sidebarSelection":}"#)
    }

    private func assertInvalidPayloadFallsBack(_ payload: String,
                                               file: StaticString = #filePath, line: UInt = #line) {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "state"
        defaults.set(Data(payload.utf8), forKey: key)

        let store = NavigationModel(defaults: defaults, key: key)

        XCTAssertEqual(store.selectedDestination, .personalLibrary, file: file, line: line)
        XCTAssertNil(store.openedAlbum, file: file, line: line)
        XCTAssertNil(store.timelineAnchor(for: .library(.personal)), file: file, line: line)
        XCTAssertNil(store.timelineAnchor(for: .favorites(.personal)), file: file, line: line)
        XCTAssertNil(defaults.object(forKey: key), file: file, line: line)
    }
}
