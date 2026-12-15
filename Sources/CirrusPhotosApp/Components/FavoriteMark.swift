import SwiftUI

/// How many files of a photo, its stack or a selection are favorites.
enum FavoriteMark: Equatable {
    case none, some, all

    /// The mark for `favorites` favorited files out of `files`; a lone item counts as one file.
    init(favorites: Int, files: Int) {
        if favorites <= 0 { self = .none } else { self = favorites >= max(files, 1) ? .all : .some }
    }
}

/// The heart for a favorite mark: outlined, striped for some favorites, or filled. Built from
/// the heart symbols, so it takes the size and style of the surrounding text or toolbar.
struct FavoriteMarkSymbol: View {
    let mark: FavoriteMark

    var body: some View {
        switch mark {
        case .none: Image(systemName: "heart")
        case .all: Image(systemName: "heart.fill")
        case .some:
            Image(systemName: "heart")
                .overlay {
                    DiagonalStripes()
                        .fill(.foreground)
                        .mask { Image(systemName: "heart.fill") }
                }
        }
    }
}

/// Diagonal stripes across the rectangle, spaced like the browser's striped heart badge.
private struct DiagonalStripes: Shape {
    func path(in rect: CGRect) -> Path {
        let period = rect.width * 0.22, width = rect.width * 0.09
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.addLines([CGPoint(x: x, y: rect.maxY), CGPoint(x: x + width, y: rect.maxY),
                           CGPoint(x: x + width + rect.height, y: rect.minY), CGPoint(x: x + rect.height, y: rect.minY)])
            path.closeSubpath()
            x += period
        }
        return path
    }
}
