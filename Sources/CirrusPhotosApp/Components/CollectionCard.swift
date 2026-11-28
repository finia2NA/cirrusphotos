import SwiftUI

/// A `CardGrid` of cards, `count` per row.
struct LazyCardGrid<Content: View>: View {
    let count: Int
    @ViewBuilder let content: Content

    var body: some View {
        LazyVGrid(columns: CardGrid.columns(count), alignment: .leading, spacing: CardGrid.spacing) { content }
    }
}

/// A square cover with the collection's title and item count below it.
struct CollectionCard<Cover: View>: View {
    let title: String
    let detail: String
    /// Between the cover and the title.
    let coverSpacing: CGFloat
    /// Between the title and the detail.
    let textSpacing: CGFloat
    var titleTruncation: Text.TruncationMode = .tail
    @ViewBuilder let cover: Cover

    var body: some View {
        VStack(alignment: .leading, spacing: coverSpacing) {
            cover
            VStack(alignment: .leading, spacing: textSpacing) {
                Text(title).font(.headline).lineLimit(1).truncationMode(titleTruncation)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
