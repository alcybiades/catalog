import SwiftUI
import ImageIO
import CatalogCore

/// Draws `MarkdownBlocks` in the theme: the reader view of a note and the
/// body of an agent's chat bubble. Tables scroll sideways on their own when
/// wider than the screen; task checkboxes call `onToggleTask` with the
/// source line, so the owner can rewrite the file.
struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlocks.Block]
    /// The note's folder, for relative image paths (nil: images by URL only).
    var baseURL: URL?
    var scope: FileScope?
    var compact = false
    var onToggleTask: ((Int, Bool) -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            ForEach(blocks) { block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlocks.Block) -> some View {
        switch block.kind {
        case .heading(let level, let text):
            InlineText(markdown: text, font: theme.body(headingStyle(level), weight: .bold), color: theme.heading)
                .padding(.top, compact ? 2 : (level <= 2 ? 10 : 4))
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            InlineText(markdown: text, font: bodyFont, color: theme.foreground)
        case .listItem(let depth, let marker, let task, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let task {
                    Button {
                        onToggleTask?(block.line, !task)
                    } label: {
                        Image(systemName: task ? "checkmark.square.fill" : "square")
                            .foregroundStyle(task ? theme.accent : theme.secondary)
                            .font(bodyFont)
                    }
                    .buttonStyle(.plain)
                    .disabled(onToggleTask == nil)
                    .accessibilityLabel(task ? "Done" : "Not done")
                    .accessibilityIdentifier("task.\(block.line)")
                } else {
                    Text(marker).font(bodyFont).foregroundStyle(theme.listMarker)
                        .frame(minWidth: 14, alignment: .trailing)
                }
                InlineText(markdown: text, font: bodyFont, color: task == true ? theme.secondary : theme.foreground,
                           strikethrough: task == true)
            }
            .padding(.leading, CGFloat(depth) * 18)
        case .quote(let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(theme.quote).frame(width: 3)
                InlineText(markdown: text, font: bodyFont.italic(), color: theme.quote)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let text):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(CodeColors.attributed(text, language: language, theme: theme)).font(theme.mono(compact ? .footnote : .callout))
                    .textSelection(.enabled)
                    .padding(12)
            }
            .background(theme.codeBlockBackground, in: RoundedRectangle(cornerRadius: 10))
        case .table(let table):
            MarkdownTableView(table: table, font: compact ? theme.body(.callout) : theme.body(.callout))
        case .rule:
            Rectangle().fill(theme.hairline).frame(height: 1).padding(.vertical, 6)
        case .image(let alt, let source):
            NoteImage(alt: alt, source: source, baseURL: baseURL, scope: scope)
        }
    }

    private var bodyFont: Font { compact ? theme.body(.callout) : theme.body(.body) }

    private func headingStyle(_ level: Int) -> Font.TextStyle {
        if compact { return level <= 2 ? .headline : .callout }
        switch level {
        case 1: return .title
        case 2: return .title2
        case 3: return .title3
        default: return .headline
        }
    }
}

/// Inline Markdown (bold, italics, code, links, strikethrough) in theme colors.
struct InlineText: View {
    let markdown: String
    var font: Font
    var color: Color
    var strikethrough = false
    @Environment(\.theme) private var theme

    var body: some View {
        Text(attributed)
            .font(font)
            .foregroundStyle(color)
            .strikethrough(strikethrough, color: color)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard var string = try? AttributedString(markdown: markdown.replacingOccurrences(of: "<br>", with: "\n"), options: options) else {
            return AttributedString(markdown)
        }
        for run in string.runs {
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { string[run.range].foregroundColor = theme.bold }
            else if intent.contains(.emphasized) { string[run.range].foregroundColor = theme.italic }
            if intent.contains(.code) {
                string[run.range].foregroundColor = theme.inlineCode
                string[run.range].font = theme.mono(.callout)
                string[run.range].backgroundColor = theme.codeBackground
            }
            if run.link != nil { string[run.range].foregroundColor = theme.accent }
        }
        return string
    }
}

/// A Markdown table: a hairline grid, a stronger rule under the header, a
/// faint header wash (as on the Mac), scrolling sideways when wide.
struct MarkdownTableView: View {
    let table: MarkdownBlocks.Table
    var font: Font
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(table.headers.indices, id: \.self) { column in
                        cell(table.headers[column], column: column, header: true)
                    }
                }
                Rectangle().fill(theme.hairline.opacity(1.6)).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                ForEach(table.rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(table.headers.indices, id: \.self) { column in
                            cell(table.rows[row].indices.contains(column) ? table.rows[row][column] : "", column: column, header: false)
                        }
                    }
                    if row < table.rows.count - 1 {
                        Rectangle().fill(theme.hairline.opacity(0.6)).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(theme.hairline))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .accessibilityIdentifier("markdown.table")
    }

    private func cell(_ text: String, column: Int, header: Bool) -> some View {
        // One line per cell: a wide table scrolls sideways rather than wrapping.
        InlineText(markdown: header ? "**\(text)**" : text, font: font, color: theme.foreground)
            .lineLimit(1)
            .fixedSize()
            .frame(minWidth: 40, alignment: alignment(column))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: alignment(column))
            .background(header ? theme.tableHeaderFill : .clear)
            .gridColumnAlignment(alignment(column))
    }

    private func alignment(_ column: Int) -> HorizontalAlignment {
        switch table.alignments.indices.contains(column) ? table.alignments[column] : .none {
        case .center: .center
        case .right: .trailing
        default: .leading
        }
    }

    private func alignment(_ column: Int) -> Alignment {
        switch table.alignments.indices.contains(column) ? table.alignments[column] : .none {
        case .center: .center
        case .right: .trailing
        default: .leading
        }
    }
}

/// An image in a note: a path relative to the note (inside the folder), or
/// an https URL.
struct NoteImage: View {
    let alt: String
    let source: String
    let baseURL: URL?
    let scope: FileScope?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let url = URL(string: source), url.scheme == "https" {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    ProgressView()
                }
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: 440, alignment: .leading)
        .accessibilityLabel(alt)
        .task(id: source) {
            guard let baseURL, let scope, URL(string: source)?.scheme == nil,
                  let path = source.removingPercentEncoding,
                  let url = try? scope.resolve(baseURL.appendingPathComponent(path).path, allowRoot: false) else { return }
            image = await Task.detached { ImageLoading.downsampled(url, maxPixels: 1600) }.value
        }
    }
}

enum ImageLoading {
    /// The image at `url`, decoded at most `maxPixels` on its long side
    /// (through a coordinated read, so iCloud files download first).
    static func downsampled(_ url: URL, maxPixels: Int) -> UIImage? {
        guard let data = try? CoordinatedFiles.read(url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
