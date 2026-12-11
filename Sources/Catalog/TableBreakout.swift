import CoreGraphics

/// Where a table sits when it may reach past the text column into the
/// page's side margins. Prose keeps to the column; a table wider than it
/// grows outward, up to the page's edges less their standard padding:
/// first rightward, so a table that only just overflows keeps its left
/// edge on the text's, then leftward too once the right margin is used up.
/// Whatever still doesn't fit scrolls sideways within that frame.
///
/// Shared by the note editor (`CodeBackgroundLayoutManager`) and the
/// Wikipedia reader (`TableView`).
enum TableBreakout {
    struct Frame: Equatable {
        /// The visible frame's left edge from the column's (≤ 0: it reaches
        /// that far into the left margin).
        var x: CGFloat
        var width: CGFloat
        /// How far the table scrolls sideways within the frame.
        var maxOffset: CGFloat
        /// How far the frame reaches into the left margin.
        var lead: CGFloat { -x }
    }

    /// - Parameters:
    ///   - column: the width the text column gives the table.
    ///   - natural: the table's full width, every column showing.
    ///   - bleed: how far the page lets it reach past the column on each
    ///     side (the page's side margin beyond the column, less its padding).
    static func frame(column: CGFloat, natural: CGFloat, bleed: CGFloat) -> Frame {
        let bleed = max(0, bleed.rounded(.down))
        guard natural > column else { return Frame(x: 0, width: column, maxOffset: 0) }
        let extra = natural - column
        let right = min(extra, bleed)
        let left = min(extra - right, bleed).rounded(.up)
        let width = column + left + right
        return Frame(x: left > 0 ? -left : 0, width: width, maxOffset: max(0, natural - width))
    }

    /// The margin a page leaves each side of its centered column, past its
    /// standard padding: what a table may grow into.
    static func bleed(pageWidth: CGFloat, maxColumn: CGFloat, padding: CGFloat) -> CGFloat {
        max(0, ((pageWidth - maxColumn) / 2 - padding).rounded(.down))
    }
}
