import SwiftUI
import CatalogCore

/// Code blocks in notes, coloured from the theme: `CodeHighlighter`'s
/// segments (keywords, strings, comments, numbers) over the code colour.
enum CodeColors {
    static func attributed(_ code: String, language: String?, theme: AppTheme) -> AttributedString {
        var result = AttributedString()
        for segment in CodeHighlighter.segments(code, language: language) {
            var piece = AttributedString(segment.text)
            switch segment.kind {
            case .plain: piece.foregroundColor = theme.code
            case .keyword: piece.foregroundColor = theme.accent
            case .string: piece.foregroundColor = theme.quote
            case .comment:
                piece.foregroundColor = theme.dim
                piece.inlinePresentationIntent = .emphasized
            case .number: piece.foregroundColor = theme.heading
            }
            result += piece
        }
        return result
    }
}
