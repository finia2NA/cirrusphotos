import CoreGraphics
import Testing
@testable import CirrusPhotosApp

@Suite struct ToolbarFitTests {
    private let widths: [String: CGFloat] = ["back": 36, "activity": 45, "more": 36, "rotate": 72, "size": 153,
                                             "sizeButtons": 72, "filter": 36]
    private let kept = ["back", "activity"]
    private let steps = [
        ToolbarFit.Step(item: "rotate"), ToolbarFit.Step(item: "size", replacement: "sizeButtons"),
        ToolbarFit.Step(item: "filter"), ToolbarFit.Step(item: "sizeButtons"),
    ]

    /// The width of `ids` with one spacing per gap and the margin.
    private func needed(_ ids: [String]) -> CGFloat {
        ids.reduce(0) { $0 + widths[$1]! } + ToolbarFit.spacing * CGFloat(ids.count - 1) + ToolbarFit.margin
    }

    private func count(_ available: CGFloat) -> Int {
        ToolbarFit.stepCount(kept: kept, steps: steps, widths: widths, available: available)
    }

    @Test func everythingFitsWithoutReplacements() {
        // The replacement is not shown at first, so its width does not count.
        #expect(count(needed(kept + ["rotate", "size", "filter"])) == 0)
    }

    @Test func hidingMakesRoomForMore() {
        let afterRotate = needed(kept + ["more", "size", "filter"])
        #expect(count(afterRotate) == 1)
        #expect(count(afterRotate - 1) == 2)
    }

    @Test func replacementTakesItsItemsPlace() {
        #expect(count(needed(kept + ["more", "sizeButtons", "filter"])) == 2)
        #expect(count(needed(kept + ["more", "sizeButtons"])) == 3)
    }

    @Test func keptItemsStayWhenNothingFits() {
        #expect(count(10) == steps.count)
    }
}
