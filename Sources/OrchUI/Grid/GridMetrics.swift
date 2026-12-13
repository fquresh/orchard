// The sizes of the card grid. They match the SwiftUI grid of `FleetCardsView`
import CoreGraphics

/// The sizes of the grid for one width of the scroll view.
///
/// Guarantees:
/// - The column count is min(6, floor((content width + 12) / 312)), and at least 1.
/// - A column is as wide as the content allows, from 300 to 420 pt. Wider content leaves room at the trailing side.
nonisolated struct GridMetrics: Equatable, Sendable {
    /// The width of the scroll view.
    let width: CGFloat

    /// The margin at each side and at the bottom of the content.
    static let margin = Tokens.Space.s5
    /// The gap between 2 columns and between 2 rows of cards.
    static let gap = Tokens.Space.s4
    /// The height of a card.
    static let cardHeight = Tokens.Size.card.height
    /// The height of a section header.
    static let headerHeight = Tokens.Size.sectionHeaderHeight
    /// The height of a collapsed section row (rule L6).
    static let summaryHeight: CGFloat = 36
    /// The height of one row in an expanded section.
    static let rowHeight = Tokens.Size.tableRowHeight
    /// The gap between 2 rows of an expanded section.
    static let rowGap = Tokens.Space.s1
    /// The padding of the box of rows.
    static let rowBoxPadding = Tokens.Space.s2

    /// The width of the content between the margins.
    var contentWidth: CGFloat { max(0, width - 2 * GridMetrics.margin) }

    /// The count of card columns. The arrow keys move by this count.
    var columns: Int { FleetCardsView.columnCount(width: contentWidth) }

    /// The width of one card column.
    var columnWidth: CGFloat {
        let count = CGFloat(columns)
        let fit = (contentWidth - (count - 1) * GridMetrics.gap) / count
        return min(Tokens.Size.card.maxWidth, max(Tokens.Size.card.minWidth, fit))
    }

    /// The frames of the cards of one row, from the leading edge of the row.
    /// Each edge snaps to the nearest pixel at `scale`, as SwiftUI places the cells of a `LazyVGrid`.
    /// So 2 cards of a row can differ in width by 1 pixel.
    func cardFrames(scale: CGFloat) -> [CGRect] {
        let scale = max(1, scale)
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        return (0..<columns).map { index in
            let minX = CGFloat(index) * (columnWidth + GridMetrics.gap)
            let left = snap(minX)
            return CGRect(x: left, y: 0, width: snap(minX + columnWidth) - left, height: GridMetrics.cardHeight)
        }
    }

    /// The width of one row of cards: the columns and their gaps. It is at most `contentWidth`.
    /// A section header, a collapsed row and a box of rows take this width too, so each part of the grid ends at
    /// the same trailing edge.
    func rowWidth(scale: CGFloat) -> CGFloat {
        min(contentWidth, cardFrames(scale: scale).last?.maxX ?? contentWidth)
    }

    /// The height of a box with `count` rows.
    static func rowBoxHeight(count: Int) -> CGFloat {
        let rows = CGFloat(max(0, count))
        return 2 * rowBoxPadding + rows * rowHeight + max(0, rows - 1) * rowGap
    }

    /// The top of the row at `index` in its box, from the top of the box.
    static func rowTop(index: Int) -> CGFloat {
        rowBoxPadding + CGFloat(index) * (rowHeight + rowGap)
    }
}
