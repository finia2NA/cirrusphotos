import XCTest
@testable import CirrusPhotosApp

final class PhotoFileKindTests: XCTestCase {
    func testSpellingsJoinAndRAWFormatsShareOneKind() {
        XCTAssertEqual(PhotoFileKind(filename: "a.JPG"), PhotoFileKind(filename: "a.jpeg"))
        XCTAssertEqual(PhotoFileKind(filename: "a.HIF"), .format("HEIC"))
        XCTAssertEqual(PhotoFileKind(filename: "a.tif"), .format("TIFF"))
        XCTAssertEqual(PhotoFileKind(filename: "a.RAF"), .raw)
        XCTAssertEqual(PhotoFileKind(filename: "a.dng"), .raw)
        XCTAssertNil(PhotoFileKind(filename: "README"))
    }

    func testChoicesListRAWFirstWithTheirFirstExtension() {
        let choices = PhotoFileKind.choices(["jpg", "raf", "tif", "jpeg"])
        XCTAssertEqual(choices.map(\.kind), [.raw, .format("JPEG"), .format("TIFF")])
        XCTAssertEqual(choices.map(\.fileExtension), ["raf", "jpg", "tif"])
    }

    func testChoicesAreOfferedOnlyForAStackWithTwoKinds() {
        XCTAssertTrue(PhotoFileKind.offered(stacks: [["jpg", "jpeg"]], singles: ["arw"]).isEmpty,
                      "two spellings of JPEG are one kind")
        XCTAssertTrue(PhotoFileKind.offered(stacks: [], singles: ["jpg", "arw"]).isEmpty, "no stack")
        XCTAssertEqual(PhotoFileKind.offered(stacks: [["hif", "raf"]], singles: ["png"]).map(\.kind),
                       [.raw, .format("HEIC"), .format("PNG")])
    }
}
