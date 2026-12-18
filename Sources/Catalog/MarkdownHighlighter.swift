import AppKit
import AVFoundation
import CoreText
import ImageIO

extension NSAttributedString.Key {
    /// A Markdown link destination (`](here)`), verbatim from the source.
    static let fileReference = NSAttributedString.Key("WriteFileReference")
    /// The target of an Obsidian-style `[[wiki link]]` — a note name or a
    /// workspace path, never a URL. Resolved against the workspace index.
    static let wikiReference = NSAttributedString.Key("WriteWikiReference")
}

/// Pads code background rects: block bands stretch back to the margin (the
/// text indent becomes interior padding) and inline chips get a little air
/// around the glyphs.
final class CodeBackgroundLayoutManager: NSLayoutManager {
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>,
                                          count rectCount: Int,
                                          forCharacterRange charRange: NSRange,
                                          color: NSColor) {
        var rects = Array(UnsafeBufferPointer(start: rectArray, count: rectCount))
        if color === Theme.codeBlockBackground {
            for i in rects.indices {
                rects[i].origin.x -= Theme.codeBlockPadding
                rects[i].size.width += Theme.codeBlockPadding
                // Overlap adjacent fill groups a hair so no seam shows
                // between the fence row and the content rows.
                rects[i] = rects[i].insetBy(dx: 0, dy: -0.5)
            }
        } else if color === Theme.codeBackground {
            for i in rects.indices {
                rects[i] = rects[i].insetBy(dx: -3, dy: 0)
            }
        }
        rects.withUnsafeBufferPointer { buffer in
            super.fillBackgroundRectArray(buffer.baseAddress!, count: rectCount,
                                          forCharacterRange: charRange, color: color)
        }
    }

    /// How far each table wider than the page is scrolled sideways, by the
    /// table's first character, per text storage (see TableScrolling.swift).
    var tableOffsets: [ObjectIdentifier: [Int: CGFloat]] = [:]
    /// How far tables may reach past the text column on each side, into the
    /// page's margins (`setTableBleed`); 0 keeps them to the column.
    var tableBleed: CGFloat = 0
    /// Bumped on every text or styling change, so table scrollers only
    /// re-measure the document when something besides a scroll changed.
    var editGeneration = 0
    /// Tables (by first character, per storage) whose live scroll shows a
    /// snapshot instead, so the text view leaves them undrawn meanwhile.
    var hiddenTables: [ObjectIdentifier: Set<Int>] = [:]
    /// Drawing a table snapshot: whole tables, unclipped by their window.
    var snapshotting = false
    /// Which checkbox is under the pointer, pressed, or animating its check.
    var taskState = TaskBoxState()

    /// Quote cards go down first, so selection and code fills draw over them.
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawQuoteCards(forGlyphRange: glyphsToShow, at: origin)
        drawTables(forGlyphRange: glyphsToShow, at: origin)
        drawClippingTables(glyphsToShow, at: origin) { super.drawBackground(forGlyphRange: $0, at: origin) }
    }

    /// A table's rows lay out shifted left by its scroll offset plus however
    /// far it reaches into the left margin, and widened by as much (plus
    /// however far it runs past the column on the right), so the fragments
    /// cover everything it shows; clicks, the caret and selection all follow
    /// the layout.
    override func setLineFragmentRect(_ fragmentRect: NSRect, forGlyphRange glyphRange: NSRange, usedRect: NSRect) {
        let (shift, extend) = tableShift(forGlyphAt: glyphRange.location)
        guard shift > 0 || extend > 0 else {
            super.setLineFragmentRect(fragmentRect, forGlyphRange: glyphRange, usedRect: usedRect)
            return
        }
        var rect = fragmentRect
        rect.origin.x -= shift
        rect.size.width += shift + extend
        var used = usedRect
        used.origin.x -= shift
        super.setLineFragmentRect(rect, forGlyphRange: glyphRange, usedRect: used)
    }

    override func processEditing(for textStorage: NSTextStorage, edited editMask: NSTextStorageEditActions,
                                 range newCharRange: NSRange, changeInLength delta: Int,
                                 invalidatedRange invalidatedCharRange: NSRange) {
        editGeneration += 1
        shiftTableOffsets(in: textStorage, edited: newCharRange, delta: delta)
        // Boxes are known by where their syntax starts, which an edit that
        // adds or removes text may move.
        if delta != 0 { taskState = TaskBoxState() }
        super.processEditing(for: textStorage, edited: editMask, range: newCharRange,
                             changeInLength: delta, invalidatedRange: invalidatedCharRange)
    }

    /// Each table's grid: a rounded frame as wide as its columns, a washed
    /// header over a stronger rule (drawn in the concealed delimiter row),
    /// hairlines between body rows, and column dividers.
    private func drawTables(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let textStorage, let textContainer = textContainers.first else { return }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let all = NSRange(location: 0, length: textStorage.length)
        // Equal tables may share one value, so tell them apart by place.
        var drawn = Set<Int>()
        textStorage.enumerateAttribute(.mdTable, in: charRange) { value, range, _ in
            guard let table = value as? TableBlock, let tableWidth = table.edges.last, table.edges.count > 1 else { return }
            var block = NSRange()
            textStorage.attribute(.mdTable, at: range.location, longestEffectiveRange: &block, in: all)
            guard drawn.insert(block.location).inserted else { return }
            if !self.snapshotting, self.hiddenTables[ObjectIdentifier(textStorage)]?.contains(block.location) == true { return }
            let glyphs = self.glyphRange(forCharacterRange: block, actualCharacterRange: nil)
            var rows: [(rect: NSRect, delimiter: Bool)] = []
            self.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, glyphRange, _ in
                let index = self.characterIndexForGlyph(at: glyphRange.location)
                let delimiter = index < textStorage.length
                    && (textStorage.attribute(.mdTableSyntax, at: index, effectiveRange: nil) as? Int) == 2
                rows.append((fragment, delimiter))
            }
            guard let first = rows.first, let last = rows.last else { return }
            let padding = textContainer.lineFragmentPadding
            // Rows of a scrolled table lie shifted left by its offset (and by
            // its reach into the left margin); the grid moves with them and
            // shows through the table's window.
            guard let tableWindow = self.tableWindow(table) else { return }
            let offset = self.tableOffset(at: block.location, in: textStorage)
            let x0 = first.rect.minX + padding + table.baseIndent
            let viewX = tableWindow.left
            let viewWidth = tableWindow.view
            let top = first.rect.minY + table.topMargin
            let bottom = last.rect.maxY - table.bottomMargin
            guard viewWidth > 4, bottom > top else { return }
            let frame = NSRect(x: x0, y: top, width: tableWidth, height: bottom - top).offsetBy(dx: origin.x, dy: origin.y)
            let window = NSRect(x: viewX, y: top, width: min(tableWidth - offset, viewWidth), height: bottom - top)
                .offsetBy(dx: origin.x, dy: origin.y)
            let radius = Theme.tableCornerRadius
            // A table wider than the page shows open where it runs on.
            let shape = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
            func hairline(from a: NSPoint, to b: NSPoint, color: NSColor) {
                let path = NSBezierPath()
                path.move(to: a)
                path.line(to: b)
                path.lineWidth = 1
                color.setStroke()
                path.stroke()
            }
            NSGraphicsContext.current?.saveGraphicsState()
            if !self.snapshotting { NSBezierPath(rect: window).addClip() }
            shape.addClip()
            if let rule = rows.first(where: { $0.delimiter }) {
                let y = (rule.rect.midY + origin.y).rounded() + 0.5
                Theme.tableHeaderFill.setFill()
                NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: y - frame.minY).fill()
                hairline(from: NSPoint(x: frame.minX, y: y), to: NSPoint(x: frame.maxX, y: y), color: Theme.tableHeaderRule)
            }
            for (previous, row) in zip(rows, rows.dropFirst()) where !row.delimiter && !previous.delimiter {
                let y = (row.rect.minY + origin.y).rounded() + 0.5
                hairline(from: NSPoint(x: frame.minX, y: y), to: NSPoint(x: frame.maxX, y: y), color: Theme.tableRule)
            }
            for edge in table.edges.dropFirst().dropLast() {
                let x = (frame.minX + edge).rounded() + 0.5
                hairline(from: NSPoint(x: x, y: frame.minY), to: NSPoint(x: x, y: frame.maxY), color: Theme.tableRule)
            }
            NSGraphicsContext.current?.restoreGraphicsState()
            NSGraphicsContext.current?.saveGraphicsState()
            if !self.snapshotting { NSBezierPath(rect: window.insetBy(dx: -1, dy: -1)).addClip() }
            let outline = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
            outline.lineWidth = 1
            Theme.tableStroke.setStroke()
            outline.stroke()
            NSGraphicsContext.current?.restoreGraphicsState()
        }
    }

    /// Each embedded quote's card spans its whole block, however little of
    /// it is being redrawn; the clip keeps the fill to the dirty rect.
    private func drawQuoteCards(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let textStorage, let textContainer = textContainers.first else { return }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let all = NSRange(location: 0, length: textStorage.length)
        var drawn = Set<ObjectIdentifier>()
        textStorage.enumerateAttribute(.mdQuoteCard, in: charRange) { value, range, _ in
            guard let card = value as? QuoteCard, drawn.insert(ObjectIdentifier(card)).inserted else { return }
            var block = NSRange()
            textStorage.attribute(.mdQuoteCard, at: range.location, longestEffectiveRange: &block, in: all)
            let glyphs = self.glyphRange(forCharacterRange: block, actualCharacterRange: nil)
            var rect = NSRect.null
            self.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in rect = rect.union(fragment) }
            guard !rect.isNull else { return }
            rect.origin.y += card.topMargin
            rect.size.height -= card.topMargin + card.bottomMargin
            card.draw(in: rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        // The source line's icon sits in the indent before its label, and an
        // arrow after it says the line goes somewhere.
        textStorage.enumerateAttribute(.mdQuoteSource, in: charRange) { value, range, _ in
            guard let source = value as? QuoteSource else { return }
            let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            let label = self.boundingRect(forGlyphRange: glyphs, in: textContainer)
            let line = self.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let midY = (label.isEmpty ? line.midY : label.midY) + origin.y
            if let icon = source.icon {
                let size = icon.size
                icon.draw(in: NSRect(x: label.minX + origin.x - size.width - source.gap, y: midY - size.height / 2,
                                     width: size.width, height: size.height),
                          from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            if let arrow = source.arrow {
                let size = arrow.size
                arrow.draw(in: NSRect(x: label.maxX + origin.x + source.gap * 0.6, y: midY - size.height / 2,
                                      width: size.width, height: size.height),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }

    /// A table's text (and its selection, in drawBackground) shows only
    /// within its frame, so a scrolled table's columns slide under its edges.
    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawClippingTables(glyphsToShow, at: origin) { super.drawGlyphs(forGlyphRange: $0, at: origin) }
        drawTaskBoxes(forGlyphRange: glyphsToShow, at: origin)
        guard let textStorage else { return }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        textStorage.enumerateAttribute(.mdImage, in: charRange) { value, range, _ in
            guard let embed = value as? ImageEmbed else { return }
            let glyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            var fragment = self.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            // Images inside a quote card keep to the card's text column.
            // The fragment also holds the paragraph's spacing (a card's
            // padding); center in the line itself.
            if let paragraph = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle {
                fragment.origin.x += paragraph.firstLineHeadIndent
                fragment.size.width -= paragraph.firstLineHeadIndent - min(0, paragraph.tailIndent)
                fragment.origin.y += paragraph.paragraphSpacingBefore
                fragment.size.height -= paragraph.paragraphSpacingBefore + paragraph.paragraphSpacing
            }
            var size = embed.size
            let maxWidth = fragment.width - 8
            if size.width > maxWidth, maxWidth > 20 {
                let scale = maxWidth / size.width
                size = NSSize(width: maxWidth, height: size.height * scale)
            }
            let drawRect = NSRect(
                x: fragment.minX + origin.x,
                y: fragment.minY + origin.y + (fragment.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
            NSGraphicsContext.current?.saveGraphicsState()
            NSBezierPath(roundedRect: drawRect,
                         xRadius: Theme.imageCornerRadius,
                         yRadius: Theme.imageCornerRadius).addClip()
            embed.image.draw(in: drawRect, from: .zero, operation: .sourceOver,
                             fraction: 1.0, respectFlipped: true,
                             hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.current?.restoreGraphicsState()
            if embed.isVideo { Self.drawPlayBadge(centeredIn: drawRect) }
            if embed.isPDF { Self.drawPageBadge(pages: embed.pageCount, in: drawRect) }
            if let duration = embed.duration { Self.drawDurationBadge(duration, in: drawRect) }
            if embed.isModel { Self.drawBadge("3D", in: drawRect) }
            if let badge = embed.documentBadge { Self.drawBadge(badge, in: drawRect) }
        }
    }

    /// A video's (or audio file's) length, in its lower-right corner.
    private static func drawDurationBadge(_ seconds: Double, in rect: NSRect) {
        let text = MediaThumbnail.format(seconds)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let badge = NSRect(x: rect.maxX - 8 - (ceil(size.width) + 14), y: rect.maxY - 8 - (size.height + 5),
                           width: ceil(size.width) + 14, height: ceil(size.height) + 5)
        guard badge.width < rect.width - 16, badge.height < rect.height - 16 else { return }
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2).fill()
        (text as NSString).draw(at: NSPoint(x: badge.minX + 7, y: badge.minY + 2.5), withAttributes: attributes)
    }

    /// A PDF's first page says it's a PDF, and how long, in its corner.
    private static func drawPageBadge(pages: Int, in rect: NSRect) {
        drawBadge(pages > 1 ? "PDF · \(pages) pages" : "PDF", in: rect)
    }

    /// A label in the embed's top-left corner ("PDF", "3D").
    private static func drawBadge(_ text: String, in rect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let badge = NSRect(x: rect.minX + 8, y: rect.maxY - 8 - (size.height + 5),
                           width: ceil(size.width) + 14, height: ceil(size.height) + 5)
        guard badge.width < rect.width - 16, badge.height < rect.height - 16 else { return }
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2).fill()
        (text as NSString).draw(at: NSPoint(x: badge.minX + 7, y: badge.minY + 2.5), withAttributes: attributes)
    }

    /// A video's poster frame wears a play button, so it isn't mistaken for a still.
    private static func drawPlayBadge(centeredIn rect: NSRect) {
        let diameter = min(44, rect.width * 0.3, rect.height * 0.3)
        guard diameter > 12 else { return }
        let circle = NSRect(x: rect.midX - diameter / 2, y: rect.midY - diameter / 2, width: diameter, height: diameter)
        NSColor.black.withAlphaComponent(0.45).setFill()
        NSBezierPath(ovalIn: circle).fill()
        let side = diameter * 0.36
        let triangle = NSBezierPath()
        triangle.move(to: NSPoint(x: circle.midX - side * 0.4, y: circle.midY - side / 2))
        triangle.line(to: NSPoint(x: circle.midX + side * 0.55, y: circle.midY))
        triangle.line(to: NSPoint(x: circle.midX - side * 0.4, y: circle.midY + side / 2))
        triangle.close()
        NSColor.white.withAlphaComponent(0.92).setFill()
        triangle.fill()
    }
}

extension NSAttributedString.Key {
    /// Marks markdown syntax characters (##, **, backticks, link urls…).
    /// The editor hides these glyphs unless the caret is on their paragraph.
    static let mdMarker = NSAttributedString.Key("mdMarker")
    /// Carries an ImageEmbed for image syntax; drawn by the layout manager.
    static let mdImage = NSAttributedString.Key("mdImage")
    /// Carries a `QuoteCard` across every line of an embedded quote; the
    /// layout manager draws the card behind them.
    static let mdQuoteCard = NSAttributedString.Key("mdQuoteCard")
    /// Carries a `QuoteSource` on a quote's source label, for its icon.
    static let mdQuoteSource = NSAttributedString.Key("mdQuoteSource")
    /// Set on lines that leave a fenced code block open, carrying its
    /// `CodeState` (language, open comment or string), so an incremental
    /// pass can resume mid-document and knows when a fence change settles.
    static let mdCodeBlock = NSAttributedString.Key("mdCodeBlock")
    /// Carries a `TableBlock` across every line of a rendered table; the
    /// layout manager draws its grid behind them.
    static let mdTable = NSAttributedString.Key("mdTable")
    /// Table syntax: 1 on the (concealed) pipes, padding and escapes
    /// between and in cells, 2 on the concealed delimiter row, 3 on one
    /// being typed. Copying keeps it; editing cells never deletes it.
    static let mdTableSyntax = NSAttributedString.Key("mdTableSyntax")
}

/// One rendered table: the source it was styled from and its column grid,
/// shared by all of its lines (so the attribute runs as one). Immutable:
/// text storage uniques equal attribute values, so a styling pass marks
/// rows with a gridless block and replaces it once the grid is known.
final class TableBlock: NSObject {
    let table: MarkdownTable.Table
    /// Column boundaries from the table's left edge; the last is its width.
    let edges: [CGFloat]
    /// The table's left edge from the text column, and its right inset.
    let baseIndent: CGFloat
    let tailInset: CGFloat
    /// Paragraph spacing above the first row and below the last that lies
    /// outside the frame.
    let topMargin: CGFloat
    let bottomMargin: CGFloat
    /// Whether it may reach past the text column into the page's margins
    /// (see `TableBreakout`); a table in an embedded quote keeps to its card.
    let bleeds: Bool
    init(table: MarkdownTable.Table, edges: [CGFloat] = [], baseIndent: CGFloat = 0, tailInset: CGFloat = 0,
         topMargin: CGFloat = 0, bottomMargin: CGFloat = 0, bleeds: Bool = false) {
        self.table = table
        self.bleeds = bleeds
        self.edges = edges
        self.baseIndent = baseIndent
        self.tailInset = tailInset
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
    }

    // Equal when drawn the same, so a restyle that changes nothing leaves
    // the text storage equal too. `table`'s ranges are where it was styled
    // and go stale as text above it changes, so they don't count (the
    // editor reads a table's current source itself).
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? TableBlock else { return false }
        return other.table.alignments == table.alignments && other.table.rows.count == table.rows.count
            && other.edges == edges && other.baseIndent == baseIndent
            && other.tailInset == tailInset && other.topMargin == topMargin && other.bottomMargin == bottomMargin
            && other.bleeds == bleeds
    }
    override var hash: Int { edges.count &* 31 &+ table.rows.count }
}

/// A resolved image embed carried as an attribute on the (concealed)
/// image syntax; the layout manager draws it inside the line fragment.
final class ImageEmbed: NSObject {
    let image: NSImage
    let size: NSSize
    /// The file (or web image) shown, for the editor's image menu.
    let url: URL
    /// A video's poster frame (or an audio file's picture): it wears a
    /// play button, and clicking it opens the file in the player.
    let isVideo: Bool
    /// The video's or audio file's length, shown on a badge.
    let duration: Double?
    /// A PDF's first page; clicking it opens the PDF.
    let isPDF: Bool
    /// The PDF's pages, shown on a badge when there's more than one.
    let pageCount: Int
    /// A 3D model's render; clicking it opens the model.
    let isModel: Bool
    /// A Word or Pages document's first page ("Word", "Pages" on its
    /// badge); clicking it opens the document.
    let documentBadge: String?
    var isDocument: Bool { documentBadge != nil }
    init(image: NSImage, size: NSSize, url: URL, isVideo: Bool = false, isPDF: Bool = false, pageCount: Int = 1,
         duration: Double? = nil, isModel: Bool = false, documentBadge: String? = nil) {
        self.image = image
        self.size = size
        self.url = url
        self.isVideo = isVideo
        self.duration = duration
        self.isPDF = isPDF
        self.pageCount = pageCount
        self.isModel = isModel
        self.documentBadge = documentBadge
    }

    /// The size an embed draws at: its pixels at the screen's scale, no
    /// wider than `Theme.maxImageWidth` (narrower lines shrink it further
    /// as it's drawn).
    static func displaySize(pixelWidth: Int, pixelHeight: Int, scale: CGFloat) -> NSSize {
        var size = NSSize(width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)
        if size.width > Theme.maxImageWidth {
            let factor = Theme.maxImageWidth / size.width
            size = NSSize(width: Theme.maxImageWidth, height: size.height * factor)
        }
        return size
    }
}

/// One embedded quote's card, shared by all of its lines (so the attribute
/// runs as one). The margins are the paragraph spacing above its first line
/// and below its last that lie outside the card.
final class QuoteCard: NSObject {
    /// The attribution's link destination, verbatim.
    let destination: String
    /// The first line of quoted text, for highlighting it at the source.
    let excerpt: String?
    let topMargin: CGFloat
    let bottomMargin: CGFloat
    init(destination: String, excerpt: String?, topMargin: CGFloat, bottomMargin: CGFloat) {
        self.destination = destination
        self.excerpt = excerpt
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
    }

    func draw(in rect: NSRect) {
        let radius = Theme.quoteCardRadius
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        Theme.quoteCardFill.setFill()
        shape.fill()
        NSGraphicsContext.current?.saveGraphicsState()
        shape.addClip()
        Theme.quoteCardRule.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: 3, height: rect.height).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        outline.lineWidth = 1
        Theme.quoteCardStroke.setStroke()
        outline.stroke()
    }
}

/// A quote's source-line decorations: the source kind's icon before the
/// label and an arrow after it. Absent while the syntax is revealed.
final class QuoteSource: NSObject {
    let icon: NSImage?
    let arrow: NSImage?
    let gap: CGFloat
    init(icon: NSImage?, arrow: NSImage?, gap: CGFloat) {
        self.icon = icon
        self.arrow = arrow
        self.gap = gap
    }
}

/// Live, in-place styling of markdown source. Content is styled; syntax
/// markers are tagged with `.mdMarker` so the view can render Obsidian-style
/// live preview (markers only visible on the active paragraph).
final class MarkdownHighlighter {

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [])
    }

    private let heading = MarkdownHighlighter.regex(#"^(#{1,6})[ \t](.*)$"#)
    static let fence = MarkdownHighlighter.regex(#"^\s*(```|~~~)"#)
    private let bullet = MarkdownHighlighter.regex(#"^(\s*)([-*+])[ \t]"#)
    private let ordered = MarkdownHighlighter.regex(#"^\s*\d+[.)][ \t]"#)
    private let quote = MarkdownHighlighter.regex(#"^\s*(>[ \t]?)+"#)
    private let rule = MarkdownHighlighter.regex(#"^\s*([-*_])(\s*\1){2,}\s*$"#)
    // Shared with EditorTextView, which uses them to continue a span's style
    // when typing at its (visually concealed) closing delimiter and to layer
    // bold/italic instead of blindly nesting delimiters.
    static let boldItalicText = MarkdownHighlighter.regex(#"(\*\*\*|___)(?=\S)(.+?)(?<=\S)\1"#)
    static let boldText = MarkdownHighlighter.regex(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#)
    // The opener may sit right after another delimiter (`***two** words*`);
    // the closer's guards are what keep this from matching inside `**bold**`.
    static let italicText = MarkdownHighlighter.regex(#"(?<!\w)(\*|_)(?![*_\s])(.+?)(?<![*_\s])\1(?![*\w])"#)
    static let inlineCode = MarkdownHighlighter.regex(#"`[^`\n]+`"#)
    static let linkText = MarkdownHighlighter.regex(#"\[((?:\\.|[^\]\\\n])*)\]\(([^)\n]*)\)"#)
    static let colorSpan = MarkdownHighlighter.regex(#"<span style="color:#([0-9A-Fa-f]{6})">(.+?)</span>"#)
    static let halfOpacitySpan = MarkdownHighlighter.regex(#"<span style="opacity:0\.5">(.+?)</span>"#)
    private static let labelEscape = MarkdownHighlighter.regex(#"\\(?=[\[\]\\])"#)

    /// Regex enumeration normally skips to the end of a rejected match. An
    /// apparent italic opener can be a star owned by a preceding bold
    /// delimiter, so resume one character later when that happens and find
    /// the real italic span that may follow.
    static func validItalicMatches(in string: String, range: NSRange,
                                   blockedByBoldMarkers blocked: [NSRange]) -> [NSTextCheckingResult] {
        var matches: [NSTextCheckingResult] = []
        var location = range.location
        let end = NSMaxRange(range)
        while location < end,
              let match = italicText.firstMatch(in: string,
                                                range: NSRange(location: location, length: end - location)) {
            let delimiterLength = match.range(at: 1).length
            let open = NSRange(location: match.range.location, length: delimiterLength)
            let close = NSRange(location: NSMaxRange(match.range) - delimiterLength, length: delimiterLength)
            if blocked.contains(where: {
                NSIntersectionRange($0, open).length > 0 || NSIntersectionRange($0, close).length > 0
            }) {
                location = match.range.location + 1
            } else {
                matches.append(match)
                location = NSMaxRange(match.range)
            }
        }
        return matches
    }

    static let imageEmbed = MarkdownHighlighter.regex(#"^\s*!\[([^\]\n]*)\]\(([^)\n]+)\)\s*$"#)
    static let wikiImageEmbed = MarkdownHighlighter.regex(#"^\s*!\[\[([^\]\n]+)\]\]\s*$"#)
    /// Obsidian wiki link: `[[Note]]`, `[[Note#Heading]]`, `[[Note|Alias]]`.
    /// The leading `!` of an embed is excluded so images keep their own rule.
    static let wikiLink = MarkdownHighlighter.regex(#"(?<!\!)\[\[([^\[\]\n|]+)(?:\|([^\[\]\n]*))?\]\]"#)
    /// Bare and angle-bracketed URLs, which GitHub turns into links too.
    static let autoLink = MarkdownHighlighter.regex(#"<((?:https?|mailto):[^>\s]+)>|(?<![\w@./:-])((?:https?://|mailto:)[^\s<>()\[\]"'`]+[^\s<>()\[\]"'`.,;:!?])"#)

    /// Headings, for resolving `#anchor` link fragments.
    static let anchorHeading = MarkdownHighlighter.regex(#"^(#{1,6})[ \t]+(.*)$"#)

    /// The document's headings in order, for the Contents menu: the visible
    /// title (inline markers stripped), level, and the line's location.
    static func outline(of text: NSString) -> [(title: String, level: Int, location: Int)] {
        var result: [(String, Int, Int)] = []
        var lineStart = 0
        var inCodeBlock = false
        while lineStart < text.length {
            let lineRange = text.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = text.substring(with: lineRange)
            let local = NSRange(location: 0, length: (line as NSString).length)
            if fence.firstMatch(in: line, range: local) != nil {
                inCodeBlock.toggle()
            } else if !inCodeBlock, let m = anchorHeading.firstMatch(in: line, range: local) {
                let raw = (line as NSString).substring(with: m.range(at: 2))
                let title = raw
                    .replacingOccurrences(of: #"\[\[([^\]|]+)(?:\|([^\]]*))?\]\]"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"<[^>]+>|[*_`~]+|\s#+\s*$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { result.append((title, m.range(at: 1).length, lineRange.location)) }
            }
            lineStart = NSMaxRange(lineRange)
        }
        return result
    }

    /// The local images, PDFs, videos and audio files a note embeds (`![alt](path)` and `![[name]]`),
    /// resolved with `resolveWiki` for wiki embeds; existing files only.
    static func embeddedImages(in text: String, from source: URL, resolveWiki: (String) -> URL?) -> [URL] {
        var urls: [URL] = []
        for line in text.components(separatedBy: .newlines) {
            let local = NSRange(location: 0, length: (line as NSString).length)
            if let m = imageEmbed.firstMatch(in: line, range: local) {
                let destination = (line as NSString).substring(with: m.range(at: 2))
                    .trimmingCharacters(in: .whitespaces)
                    .split(separator: " ").first.map(String.init) ?? ""
                if let url = FileReference.resolve(destination.trimmingCharacters(in: CharacterSet(charactersIn: "<>")), from: source) {
                    urls.append(url)
                }
            } else if let m = wikiImageEmbed.firstMatch(in: line, range: local),
                      let url = resolveWiki((line as NSString).substring(with: m.range(at: 1))) {
                urls.append(url)
            }
        }
        var seen = Set<String>()
        return urls.filter { url in
            FileManager.default.fileExists(atPath: url.path) && [.image, .pdf, .video, .audio, .model, .document].contains(FileKind.classify(url))
                && seen.insert(url.standardizedFileURL.path).inserted
        }
    }

    /// The line range of the heading an `#anchor` names. Both sides are
    /// slugged, so a GitHub fragment (`#my-heading`) and an Obsidian one
    /// (`#My Heading`) find the same line.
    static func headingRange(forAnchor anchor: String, in text: NSString) -> NSRange? {
        let wanted = FileReference.slug(anchor)
        guard !wanted.isEmpty else { return nil }
        var lineStart = 0
        var inCodeBlock = false
        while lineStart < text.length {
            let lineRange = text.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = text.substring(with: lineRange)
            let local = NSRange(location: 0, length: (line as NSString).length)
            if fence.firstMatch(in: line, range: local) != nil {
                inCodeBlock.toggle()
            } else if !inCodeBlock, let m = anchorHeading.firstMatch(in: line, range: local),
                      FileReference.slug((line as NSString).substring(with: m.range(at: 2))) == wanted {
                return lineRange
            }
            lineStart = NSMaxRange(lineRange)
        }
        return nil
    }

    /// Directory of the current document; relative image paths resolve here.
    var baseDirectory: URL?
    /// Resolves a wiki-link target against the workspace so unresolved
    /// links can be drawn as broken. Nil (no folder open) means "assume
    /// resolvable" — the click handler falls back to sibling lookup.
    var resolveWikiLink: ((String) -> URL?)?
    /// Called (on main, outside a highlight pass) when an async image load
    /// finishes and the document should re-render.
    var onImageLoaded: (() -> Void)?
    /// The caret. An embedded quote containing it shows its syntax, dimmed,
    /// so the attribution can be edited.
    var revealLocation: Int?
    /// Spaces just typed at the end of a table cell, with the caret still
    /// after them. In the source they're the cell's padding until more text
    /// follows, but concealing them would swallow the keystroke, so they show.
    var shownCellPadding: NSRange?

    private var loadedEmbeds: [String: ImageEmbed] = [:]
    private var failedImagePaths: Set<String> = []
    private var imagesInFlight: Set<String> = []

    private enum EmbedState {
        case loaded(ImageEmbed)
        case pending
        case failed
    }

    /// Resolves and (asynchronously, via the shared ImageLoader thumbnail
    /// pipeline) loads an embedded image; never decodes on the main thread.
    private func embedState(path rawPath: String) -> EmbedState {
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        // A web image (a quoted Wikipedia figure) downloads instead.
        if let remote = URL(string: trimmed), ["http", "https"].contains(remote.scheme?.lowercased() ?? "") {
            return remoteEmbedState(remote)
        }
        let path = trimmed.removingPercentEncoding ?? rawPath
        let expanded = (path as NSString).expandingTildeInPath
        let url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else if let baseDirectory {
            url = baseDirectory.appendingPathComponent(expanded)
        } else {
            return .failed
        }
        let key = url.path
        if let embed = loadedEmbeds[key] { return .loaded(embed) }
        if failedImagePaths.contains(key) { return .failed }
        if imagesInFlight.contains(key) { return .pending }
        guard FileManager.default.fileExists(atPath: key) else { return .failed }
        imagesInFlight.insert(key)
        if MediaThumbnail.isMedia(url) {
            // A video embeds as its poster frame (an audio file as its
            // artwork or waveform), through the cached thumbnail pipeline,
            // with its duration read off the main thread.
            MediaThumbnail.loadDuration(url) { [weak self] seconds in
                guard let self else { return }
                let finish = self.embedLoaded(key: key, url: url, isVideo: true, duration: seconds)
                guard seconds != nil else { finish(nil); return }
                ImageLoader.shared.thumbnail(url, pixels: 768, completion: finish)
            }
            return .pending
        }
        let finish = embedLoaded(key: key, url: url, isVideo: false)
        if EmbeddedQuote.isVideo(url) {
            // A movie AVFoundation can't open has no poster (said outside
            // this highlight pass).
            DispatchQueue.main.async { finish(nil) }
        } else if PDFThumbnail.isPDF(url) {
            // A PDF embeds as its first page, through the same cached
            // thumbnail pipeline, with its page count read off the main thread.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let pages = PDFThumbnail.pageCount(url)
                DispatchQueue.main.async {
                    guard let self else { return }
                    let finish = self.embedLoaded(key: key, url: url, isVideo: false, pdfPages: pages ?? 0)
                    guard pages != nil else { finish(nil); return }
                    ImageLoader.shared.thumbnail(url, pixels: 768, completion: finish)
                }
            }
        } else {
            ImageLoader.shared.thumbnail(url, pixels: 768, completion: finish)
        }
        return .pending
    }

    /// Wikimedia asks clients for a descriptive User-Agent.
    private static let remoteSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = ["User-Agent": "Catalog/1.0 (macOS notes and Wikipedia reader)"]
        configuration.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 128 << 20)
        return URLSession(configuration: configuration)
    }()

    private func remoteEmbedState(_ url: URL) -> EmbedState {
        let key = url.absoluteString
        if let embed = loadedEmbeds[key] { return .loaded(embed) }
        if failedImagePaths.contains(key) { return .failed }
        if imagesInFlight.contains(key) { return .pending }
        imagesInFlight.insert(key)
        let finish = embedLoaded(key: key, url: url, isVideo: false)
        Self.remoteSession.dataTask(with: url) { data, response, _ in
            var image: CGImage?
            if let data, (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               let source = CGImageSourceCreateWithData(data as CFData, nil) {
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 768,
                ] as CFDictionary)
            }
            DispatchQueue.main.async { finish(image) }
        }.resume()
        return .pending
    }

    /// Records a finished load (or failure) and asks for a re-render.
    /// `pdfPages` is set for a PDF: its page count.
    private func embedLoaded(key: String, url: URL, isVideo: Bool, pdfPages: Int? = nil, duration: Double? = nil) -> (CGImage?) -> Void {
        return { [weak self] cgImage in
            guard let self else { return }
            imagesInFlight.remove(key)
            if let cgImage {
                let size = ImageEmbed.displaySize(pixelWidth: cgImage.width, pixelHeight: cgImage.height,
                                                  scale: NSScreen.main?.backingScaleFactor ?? 2)
                let image = NSImage(cgImage: cgImage, size: size)
                loadedEmbeds[key] = ImageEmbed(image: image, size: size, url: url, isVideo: isVideo,
                                               isPDF: pdfPages != nil, pageCount: pdfPages ?? 1, duration: duration,
                                               isModel: ModelFile.isModel(url), documentBadge: DocumentFormat(url: url)?.badge)
            } else {
                failedImagePaths.insert(key)
            }
            onImageLoaded?()
        }
    }

    private var isHighlighting = false

    /// Fonts, semantic colors and paragraph styles for a pass. Theme's
    /// getters hit UserDefaults or NSFontManager on every call, so lines
    /// share these; full passes rebuild them.
    private final class Style {
        let family: String
        let fontSize: CGFloat
        let baseAttributes = Theme.baseAttributes
        let baseFont: NSFont
        let monoFont: NSFont
        let concealedFont: NSFont
        /// Levels 1, 2, 3, and 4–6.
        let headingFonts: [NSFont]
        let headingParagraph: NSParagraphStyle
        let codeParagraph: NSParagraphStyle
        let bold: (font: NSFont, synthetic: Bool)
        let italic: (font: NSFont, synthetic: Bool)
        let boldItalic: (font: NSFont, syntheticBold: Bool, syntheticItalic: Bool)
        let bulletGlyph: CGGlyph
        /// Extra width added (via kerning) to the space after a list/quote
        /// marker so the gap is a consistent half-em. Proportional fonts have
        /// narrow spaces (~0.25em in Hoefler), which makes the gap after a
        /// bullet look cramped; monospace fonts need no correction.
        let markerKern: CGFloat
        let boldColor = Theme.bold, headingColor = Theme.heading, italicColor = Theme.italic
        let codeAmber = Theme.codeAmber, listMarker = Theme.listMarker
        let quote = Theme.quote, link = Theme.link
        let syntax = Theme.palette.syntax
        private var hangingIndents: [String: NSParagraphStyle] = [:]

        // Embedded quote cards: the spacing outside the card, the padding
        // inside it, the text's inset from the column, and the source line.
        lazy var cardMargin = (fontSize * 0.45).rounded()
        lazy var cardPadding = (fontSize * 0.7).rounded()
        lazy var cardInset = (fontSize * 1.0).rounded()
        lazy var cardTail = (fontSize * 0.9).rounded()
        lazy var sourceFont = Theme.interfaceFont(size: (fontSize * 0.72).rounded())
        lazy var sourceTitleFont = NSFontManager.shared.convert(sourceFont, toHaveTrait: .boldFontMask)
        lazy var sourceGap = (fontSize * 0.35).rounded()
        lazy var sourceIconWidth = (fontSize * 0.9).rounded()
        lazy var accent = Theme.quoteAccent
        private var cardParagraphs: [String: NSParagraphStyle] = [:]
        private var icons: [String: NSImage] = [:]

        /// A card line's paragraph: inset on both sides, with the card's
        /// margin and padding above its first line and below its last.
        func cardParagraph(first: Bool, last: Bool, extraIndent: CGFloat = 0, spacingBefore: CGFloat = 0,
                           fixedHeight: CGFloat? = nil, minimumHeight: CGFloat? = nil) -> NSParagraphStyle {
            let key = "\(first)|\(last)|\(extraIndent)|\(spacingBefore)|\(fixedHeight ?? -1)|\(minimumHeight ?? -1)"
            if let cached = cardParagraphs[key] { return cached }
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = Theme.lineHeightMultiple
            style.firstLineHeadIndent = cardInset + extraIndent
            style.headIndent = cardInset + extraIndent
            style.tailIndent = -cardTail
            style.paragraphSpacingBefore = first ? cardMargin + cardPadding : spacingBefore
            style.paragraphSpacing = last ? cardMargin + cardPadding : 0
            if let fixedHeight {
                style.lineHeightMultiple = 0
                style.minimumLineHeight = fixedHeight
                style.maximumLineHeight = fixedHeight
            }
            if let minimumHeight { style.minimumLineHeight = minimumHeight }
            cardParagraphs[key] = style
            return style
        }

        /// SF Symbols for source lines, tinted and sized to the source font.
        func icon(_ name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
            let key = "\(name)|\(pointSize)"
            if let cached = icons[key] { return cached }
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            icons[key] = image
            return image
        }

        init(family: String, fontSize: CGFloat) {
            self.family = family
            self.fontSize = fontSize
            baseFont = Theme.font(size: fontSize)
            monoFont = Theme.codeFont(size: (fontSize * 0.9).rounded())
            concealedFont = Theme.font(size: 0.1)
            headingFonts = [1.5, 1.3, 1.15, 1.0].map { Theme.font(size: (fontSize * $0).rounded()) }
            headingParagraph = Theme.paragraphStyle(spacingBefore: fontSize * 0.42,
                                                    spacingAfter: fontSize * 0.20)
            // Code lines are indented; the layout manager stretches the
            // block's background band back to the margin, so the indent
            // reads as the band's interior padding.
            let code = NSMutableParagraphStyle()
            code.lineHeightMultiple = Theme.lineHeightMultiple
            code.firstLineHeadIndent = Theme.codeBlockPadding
            code.headIndent = Theme.codeBlockPadding
            codeParagraph = code
            bold = Theme.boldFont(size: fontSize)
            italic = Theme.italicFont(size: fontSize)
            boldItalic = Theme.boldItalicFont(size: fontSize)
            var character: UniChar = 0x2022
            var glyph: CGGlyph = 0
            bulletGlyph = CTFontGetGlyphsForCharacters(baseFont, &character, &glyph, 1) ? glyph : 0
            let spaceWidth = (" " as NSString).size(withAttributes: [.font: baseFont]).width
            markerKern = max(0, fontSize * 0.5 - spaceWidth)
        }

        /// List/quote lines get a base indent, and their wrapped lines align
        /// with the text after the marker (a hanging indent, including the
        /// widened marker gap).
        func hangingIndent(prefix: String, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
            let key = "\(spacingBefore)|\(prefix)"
            if let cached = hangingIndents[key] { return cached }
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = Theme.lineHeightMultiple
            style.paragraphSpacingBefore = spacingBefore
            let baseIndent = fontSize
            style.firstLineHeadIndent = baseIndent
            var displayedPrefix = prefix
            if let marker = displayedPrefix.firstIndex(where: { !$0.isWhitespace }),
               "-*+".contains(displayedPrefix[marker]) {
                displayedPrefix.replaceSubrange(marker...marker, with: "•")
            }
            style.headIndent = baseIndent + markerKern
                + (displayedPrefix as NSString).size(withAttributes: [.font: baseFont]).width
            hangingIndents[key] = style
            return style
        }

        // Task checkboxes: the box's side and place, and where the text
        // after it starts. The box centers where a bullet would, and the
        // text starts where a bullet's does, unless the box needs more room.
        lazy var bulletWidth = ("\u{2022}" as NSString).size(withAttributes: [.font: baseFont]).width
        lazy var spaceWidth = (" " as NSString).size(withAttributes: [.font: baseFont]).width
        lazy var taskSide = max(9, (baseFont.capHeight * 1.15).rounded())
        lazy var taskTextOffset = max(bulletWidth + spaceWidth + markerKern,
                                      bulletWidth / 2 + taskSide / 2 + max(4, fontSize * 0.25))
        lazy var checkedText = Theme.foreground.withAlphaComponent(0.5)
        private var taskBoxes: [Bool: TaskBox] = [:]
        private var taskIndents: [String: NSParagraphStyle] = [:]

        func taskBox(checked: Bool) -> TaskBox {
            if let cached = taskBoxes[checked] { return cached }
            let box = TaskBox(checked: checked, side: taskSide, center: bulletWidth / 2, lift: baseFont.capHeight / 2)
            taskBoxes[checked] = box
            return box
        }

        /// A task line's paragraph: as a list item's, with wrapped lines
        /// aligned under the text after the box.
        func taskIndent(indent: String, spacingBefore: CGFloat) -> NSParagraphStyle {
            let key = "\(spacingBefore)|\(indent)"
            if let cached = taskIndents[key] { return cached }
            let style = NSMutableParagraphStyle()
            style.lineHeightMultiple = Theme.lineHeightMultiple
            style.paragraphSpacingBefore = spacingBefore
            style.firstLineHeadIndent = fontSize
            style.headIndent = fontSize + (indent as NSString).size(withAttributes: [.font: baseFont]).width + taskTextOffset
            taskIndents[key] = style
            return style
        }
    }

    private var style: Style?

    /// Draws an unordered Markdown marker as a typographic bullet without
    /// changing the backing source character.
    private func substituteBulletGlyph(_ ts: NSTextStorage, markerRange: NSRange, style: Style) {
        guard style.bulletGlyph != 0,
              let info = NSGlyphInfo(cgGlyph: style.bulletGlyph, for: style.baseFont,
                                     baseString: (ts.string as NSString).substring(with: markerRange)) else { return }
        ts.addAttribute(.glyphInfo, value: info, range: markerRange)
    }

    /// Widens the marker's trailing space via kerning.
    private func widenMarkerGap(_ ts: NSTextStorage, markerRange: NSRange, style: Style) {
        guard style.markerKern > 0.1 else { return }
        ts.addAttribute(.kern, value: style.markerKern, range: NSRange(location: NSMaxRange(markerRange) - 1, length: 1))
    }

    /// Restyles the whole document, then conceals every syntax marker by
    /// shrinking it to a ~0pt font — WYSIWYG: the markdown stays in the file
    /// but is never shown. Attribute-only concealment keeps TextKit layout
    /// fully consistent.
    func highlight(_ textStorage: NSTextStorage) {
        style = nil
        restyle(textStorage, from: 0, to: nil)
    }

    /// Restyles just the lines `edited` (in current coordinates) touches,
    /// matching a full pass: the lines either side too (list spacing reads
    /// the previous line), then onward until a line's fenced-code state is
    /// what it was before the edit.
    func highlight(_ textStorage: NSTextStorage, edited: NSRange) {
        let text = textStorage.string as NSString
        let location = min(edited.location, text.length)
        // Through the character after the edit: an inserted newline leaves
        // the rest of its line as a new line.
        let lines = text.lineRange(for: NSRange(location: location,
                                                length: min(edited.length + 1, text.length - location)))
        var start = lines.location, end = NSMaxRange(lines)
        if start > 0 { start = text.lineRange(for: NSRange(location: start - 1, length: 0)).location }
        if end < text.length { end = NSMaxRange(text.lineRange(for: NSRange(location: end, length: 0))) }
        restyle(textStorage, from: start, to: end)
    }

    /// Restyles the whole lines `range` covers, e.g. an embedded quote the
    /// caret entered or left.
    func highlight(_ textStorage: NSTextStorage, lines range: NSRange) {
        let text = textStorage.string as NSString
        guard text.length > 0 else { return }
        let location = min(range.location, text.length)
        let lines = text.lineRange(for: NSRange(location: location, length: min(range.length, text.length - location)))
        restyle(textStorage, from: lines.location, to: NSMaxRange(lines))
    }

    /// The quote run, embedded quote, and card the current pass last styled,
    /// so a block is parsed once rather than once per line.
    private var cardCache: (run: NSRange, block: EmbeddedQuote.Block?, card: QuoteCard?, revealed: Bool)?

    private func quoteCard(at lineRange: NSRange, text: NSString, style: Style)
        -> (block: EmbeddedQuote.Block, card: QuoteCard, revealed: Bool)? {
        if let cache = cardCache, NSLocationInRange(lineRange.location, cache.run) {
            guard let block = cache.block, let card = cache.card else { return nil }
            return (block, card, cache.revealed)
        }
        guard let run = EmbeddedQuote.quoteRun(containing: lineRange.location, in: text) else { return nil }
        let block = EmbeddedQuote.block(in: run, text: text)
        let card = block.map {
            QuoteCard(destination: $0.attribution.destination, excerpt: EmbeddedQuote.excerpt(of: $0, in: text),
                      topMargin: style.cardMargin, bottomMargin: style.cardMargin)
        }
        // The caret at the end of the attribution line is still inside.
        var contentEnd = NSMaxRange(run)
        if contentEnd > run.location, text.character(at: contentEnd - 1) == 0x0A { contentEnd -= 1 }
        let revealed = revealLocation.map { $0 >= run.location && $0 <= contentEnd } ?? false
        cardCache = (run, block, card, revealed)
        guard let block, let card else { return nil }
        return (block, card, revealed)
    }

    private static let cardImage = MarkdownHighlighter.regex(#"^!\[([^\]\n]*)\]\(([^)\n]+)\)\s*$"#)

    /// Styles one line of an embedded quote as part of its card. Returns
    /// true when the line is finished (the source line and images), false
    /// when body text still wants the inline rules.
    private func styleQuoteCardLine(_ ts: NSTextStorage, line: String, lineRange: NSRange,
                                    block: EmbeddedQuote.Block, card: QuoteCard, revealed: Bool,
                                    style: Style) -> Bool {
        let local = NSRange(location: 0, length: (line as NSString).length)
        func global(_ r: NSRange) -> NSRange { NSRange(location: lineRange.location + r.location, length: r.length) }
        func conceal(_ r: NSRange) {
            ts.addAttribute(.foregroundColor, value: Theme.dim, range: r)
            if !revealed { ts.addAttribute(.mdMarker, value: true, range: r) }
        }
        ts.addAttribute(.mdQuoteCard, value: card, range: lineRange)
        let first = lineRange.location == block.range.location

        if lineRange.location >= block.attribution.line.location {
            let attribution = block.attribution
            let labelRange = attribution.labelRange
            ts.addAttributes([.font: style.sourceFont, .foregroundColor: Theme.dim], range: lineRange)
            let extra = revealed ? 0 : style.sourceIconWidth + style.sourceGap
            ts.addAttribute(.paragraphStyle,
                            value: style.cardParagraph(first: false, last: true, extraIndent: extra,
                                                       spacingBefore: (style.fontSize * 0.4).rounded()),
                            range: lineRange)
            conceal(NSRange(location: lineRange.location, length: labelRange.location - lineRange.location))
            var contentEnd = NSMaxRange(lineRange)
            if contentEnd > lineRange.location, (ts.string as NSString).character(at: contentEnd - 1) == 0x0A { contentEnd -= 1 }
            conceal(NSRange(location: NSMaxRange(labelRange), length: contentEnd - NSMaxRange(labelRange)))
            guard labelRange.length > 0 else { return true }
            // "Title § Section": the title leads, the section steps back.
            ts.addAttributes([.font: style.sourceTitleFont, .foregroundColor: style.accent], range: labelRange)
            let label = (ts.string as NSString).substring(with: labelRange) as NSString
            let section = label.range(of: " § ")
            if section.location != NSNotFound {
                ts.addAttributes([.font: style.sourceFont, .foregroundColor: Theme.secondary],
                                 range: NSRange(location: labelRange.location + section.location,
                                                length: labelRange.length - section.location))
            }
            ts.addAttribute(.fileReference, value: attribution.destination, range: labelRange)
            Self.labelEscape.enumerateMatches(in: label as String, range: NSRange(location: 0, length: label.length)) { m, _, _ in
                if let m { conceal(NSRange(location: labelRange.location + m.range.location, length: 1)) }
            }
            // Also marks the label as the card's own link (body text may hold others).
            let iconSize = (style.fontSize * 0.68).rounded()
            ts.addAttribute(.mdQuoteSource, value: QuoteSource(
                icon: revealed ? nil : style.icon(EmbeddedQuote.symbolName(for: attribution.destination),
                                                  pointSize: iconSize, color: style.accent),
                arrow: revealed ? nil : style.icon("arrow.up.right", pointSize: (iconSize * 0.72).rounded(), color: Theme.secondary),
                gap: style.sourceGap), range: labelRange)
            return true
        }

        ts.addAttribute(.foregroundColor, value: Theme.foreground, range: lineRange)
        guard let prefix = quote.firstMatch(in: line, range: local) else { return false }
        conceal(global(prefix.range))
        let rest = NSRange(location: NSMaxRange(prefix.range), length: local.length - NSMaxRange(prefix.range))
        let content = (line as NSString).substring(with: rest)
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A bare `>` separates paragraphs; concealed, it's a short gap.
            ts.addAttribute(.paragraphStyle,
                            value: revealed ? style.cardParagraph(first: first, last: false)
                                : style.cardParagraph(first: first, last: false, fixedHeight: (style.fontSize * 0.55).rounded()),
                            range: lineRange)
            return true
        }
        if !revealed, let m = Self.cardImage.firstMatch(in: content, range: NSRange(location: 0, length: (content as NSString).length)) {
            guard case .loaded(let embed) = embedState(path: (content as NSString).substring(with: m.range(at: 2))) else {
                // Loading, or missing: the syntax stays, dimmed, as for any image.
                ts.addAttributes([.foregroundColor: Theme.dim,
                                  .paragraphStyle: style.cardParagraph(first: first, last: false)], range: lineRange)
                return true
            }
            ts.addAttributes([
                .paragraphStyle: style.cardParagraph(first: first, last: false, minimumHeight: embed.size.height + 12),
                .mdImage: embed,
            ], range: lineRange)
            conceal(global(rest))
            return true
        }
        ts.addAttribute(.paragraphStyle, value: style.cardParagraph(first: first, last: false), range: lineRange)
        return false
    }

    // MARK: - Tables

    /// The last block of row-like lines scanned for a table, per quoting,
    /// and its table: a pass scans each block once, not once per line.
    private var tableCache: [Bool: (block: NSRange, table: TableBlock?)]?
    /// Tables styled this pass, laid out once all their lines are.
    private var styledTables: [TableBlock] = []

    private func tableRow(at lineRange: NSRange, text: NSString, quoted: Bool, limit: Int?)
        -> (TableBlock, MarkdownTable.Row)? {
        var table: TableBlock?
        if let cached = tableCache?[quoted], NSLocationInRange(lineRange.location, cached.block) {
            table = cached.table
        } else {
            guard let scan = MarkdownTable.scan(containing: lineRange.location, in: text, quoted: quoted, limit: limit)
            else { return nil }
            table = scan.table.map { TableBlock(table: $0, bleeds: !quoted) }
            if let table { styledTables.append(table) }
            if tableCache == nil { tableCache = [:] }
            tableCache?[quoted] = (scan.block, table)
        }
        guard let table, let row = table.table.rows.first(where: { $0.line.location == lineRange.location })
        else { return nil }
        return (table, row)
    }

    /// The (unquoted) table around `location` now, and the one styled there
    /// before, as either may reach past the lines an edit touched.
    private func tableExtents(around location: Int, in ts: NSTextStorage) -> [NSRange] {
        var extents: [NSRange] = []
        let text = ts.string as NSString
        guard location < text.length else { return extents }
        var stale = NSRange()
        if ts.attribute(.mdTable, at: location, longestEffectiveRange: &stale,
                        in: NSRange(location: 0, length: ts.length)) != nil {
            extents.append(stale)
        }
        if let table = MarkdownTable.table(containing: location, in: text) { extents.append(table.range) }
        return extents
    }

    /// Styles one table row before the inline rules run: the pipes and
    /// padding between cells conceal, the header is bold, and the delimiter
    /// row conceals whole (the layout manager draws the header's rule in
    /// it). Returns true when the line is finished.
    private func styleTableRow(_ ts: NSTextStorage, row: MarkdownTable.Row, table: TableBlock,
                               text: NSString, style: Style) -> Bool {
        ts.addAttribute(.mdTable, value: table, range: row.line)
        var contentEnd = NSMaxRange(row.line)
        while contentEnd > row.line.location, [0x0A, 0x0D].contains(text.character(at: contentEnd - 1)) { contentEnd -= 1 }
        func conceal(_ range: NSRange, kind: Int = 1) {
            guard range.length > 0 else { return }
            ts.addAttributes([.mdMarker: true, .mdTableSyntax: kind, .foregroundColor: Theme.dim], range: range)
        }
        if row.kind == .delimiter {
            let content = NSRange(location: row.line.location, length: contentEnd - row.line.location)
            // While it's being typed (the caret on it), it shows, dimmed.
            if let caret = revealLocation, caret >= row.line.location, caret <= contentEnd {
                ts.addAttributes([.mdTableSyntax: 3, .foregroundColor: Theme.dim], range: content)
            } else {
                conceal(content, kind: 2)
            }
            return true
        }
        var position = row.line.location
        for (index, cell) in row.cells.enumerated() {
            conceal(NSRange(location: position, length: cell.content.location - position))
            position = NSMaxRange(shownContent(cell, in: text))
            // An escaped pipe shows as a pipe.
            let content = text.substring(with: cell.content) as NSString
            var search = NSRange(location: 0, length: content.length)
            while search.length > 0 {
                let found = content.range(of: "\\|", options: .literal, range: search)
                guard found.location != NSNotFound else { break }
                conceal(NSRange(location: cell.content.location + found.location, length: 1))
                search = NSRange(location: NSMaxRange(found), length: content.length - NSMaxRange(found))
            }
            // Cells past the header's count aren't part of the table (GitHub
            // drops them); they stay visible, faintly, so they can be fixed.
            if index >= table.table.columnCount {
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: cell.content)
            }
        }
        conceal(NSRange(location: position, length: contentEnd - position))
        if row.kind == .header {
            let (font, synthetic) = style.bold
            for cell in row.cells where cell.content.length > 0 {
                ts.addAttribute(.font, value: font, range: cell.content)
                if let color = style.boldColor { ts.addAttribute(.foregroundColor, value: color, range: cell.content) }
                if synthetic { ts.addAttribute(.strokeWidth, value: -3.0, range: cell.content) }
            }
        }
        return false
    }

    /// A cell's text as it shows: its content, and spaces just typed after
    /// it (`shownCellPadding`).
    private func shownContent(_ cell: MarkdownTable.Cell, in text: NSString) -> NSRange {
        guard let padding = shownCellPadding, padding.length > 0, padding.location == NSMaxRange(cell.content),
              NSMaxRange(padding) <= NSMaxRange(cell.range), NSMaxRange(padding) <= text.length,
              text.substring(with: padding).allSatisfy({ $0 == " " }) else { return cell.content }
        return NSRange(location: cell.content.location, length: NSMaxRange(padding) - cell.content.location)
    }

    /// Aligns a styled table's cells into columns, each as wide as its
    /// widest cell. A cell's text is placed by kerning the concealed
    /// characters before it — the first carries the gap to the column's
    /// divider and the last the rest, so a click lands in the nearer cell —
    /// and a row's first cell by its paragraph indent. The source keeps its
    /// own spacing. Rows never wrap: a table wider than the column reaches
    /// into the page's margins, and past those scrolls sideways, instead of
    /// breaking apart.
    private func layOutTable(_ placeholder: TableBlock, in ts: NSTextStorage, style: Style) {
        let table = placeholder.table
        guard NSMaxRange(table.range) <= ts.length else { return }
        func width(_ range: NSRange) -> CGFloat {
            range.length > 0 ? ts.attributedSubstring(from: range).size().width : 0
        }
        let textRows = table.textRows
        let columns = max(table.columnCount, textRows.map(\.cells.count).max() ?? 0)
        guard columns > 0 else { return }
        let padding = (style.fontSize * 0.6).rounded()
        let rowPadding = (style.fontSize * 0.28).rounded()
        let margin = (style.fontSize * 0.5).rounded()
        var contentWidths: [[CGFloat]] = []
        var columnWidths = [CGFloat](repeating: (style.fontSize * 1.2).rounded(), count: columns)
        for row in textRows {
            let widths = row.cells.map { width(shownContent($0, in: ts.string as NSString)) }
            for (column, value) in widths.enumerated() { columnWidths[column] = max(columnWidths[column], value.rounded(.up)) }
            contentWidths.append(widths)
        }
        var edges: [CGFloat] = [0]
        for value in columnWidths { edges.append(edges[edges.count - 1] + value + padding * 2) }

        func paragraph(at location: Int) -> NSMutableParagraphStyle {
            let current = ts.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle
            return (current?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        }
        let firstStyle = paragraph(at: table.range.location)
        let lastStyle = paragraph(at: table.rows[table.rows.count - 1].line.location)
        let block = TableBlock(table: table, edges: edges, baseIndent: firstStyle.firstLineHeadIndent,
                               tailInset: firstStyle.tailIndent < 0 ? -firstStyle.tailIndent : 0,
                               topMargin: firstStyle.paragraphSpacingBefore + margin,
                               bottomMargin: lastStyle.paragraphSpacing + margin, bleeds: placeholder.bleeds)
        ts.addAttribute(.mdTable, value: block, range: table.range)

        var textIndex = 0
        for (index, row) in table.rows.enumerated() {
            let paragraph = paragraph(at: row.line.location)
            paragraph.lineBreakMode = .byClipping
            if row.kind == .delimiter {
                guard ts.attribute(.mdMarker, at: row.line.location, effectiveRange: nil) != nil else {
                    ts.addAttribute(.paragraphStyle, value: paragraph, range: row.line)
                    continue
                }
                paragraph.lineHeightMultiple = 0
                paragraph.minimumLineHeight = 1
                paragraph.maximumLineHeight = 1
                paragraph.paragraphSpacingBefore = 0
                paragraph.paragraphSpacing = 0
                ts.addAttribute(.paragraphStyle, value: paragraph, range: row.line)
                continue
            }
            let widths = contentWidths[textIndex]
            textIndex += 1
            func target(_ column: Int) -> CGFloat {
                let alignment = column < table.alignments.count ? table.alignments[column] : .none
                let slack = columnWidths[column] - widths[column]
                switch alignment {
                case .right: return edges[column] + padding + slack
                case .center: return edges[column] + padding + (slack / 2).rounded()
                case .none, .left: return edges[column] + padding
                }
            }
            if index == 0 { paragraph.paragraphSpacingBefore += margin }
            if index == table.rows.count - 1 { paragraph.paragraphSpacing += margin }
            paragraph.paragraphSpacingBefore += rowPadding
            paragraph.paragraphSpacing += rowPadding
            guard let firstCell = row.cells.first else {
                ts.addAttribute(.paragraphStyle, value: paragraph, range: row.line)
                continue
            }
            let lead = width(NSRange(location: row.line.location, length: firstCell.content.location - row.line.location))
            paragraph.firstLineHeadIndent = block.baseIndent + max(0, target(0) - lead)
            paragraph.headIndent = paragraph.firstLineHeadIndent
            ts.addAttribute(.paragraphStyle, value: paragraph, range: row.line)
            var x = max(lead, target(0)) + widths[0]
            for column in row.cells.indices.dropFirst() {
                let previousEnd = NSMaxRange(shownContent(row.cells[column - 1], in: ts.string as NSString))
                let separator = NSRange(location: previousEnd, length: row.cells[column].content.location - previousEnd)
                guard separator.length > 0 else { continue }
                let total = max(0, target(column) - x - width(separator))
                if separator.length > 1 {
                    let firstChar = NSRange(location: separator.location, length: 1)
                    let toDivider = min(total, max(0, edges[column] - x - width(firstChar)))
                    ts.addAttribute(.kern, value: toDivider, range: firstChar)
                    ts.addAttribute(.kern, value: total - toDivider,
                                    range: NSRange(location: NSMaxRange(separator) - 1, length: 1))
                } else {
                    ts.addAttribute(.kern, value: total, range: separator)
                }
                x = max(target(column), x + width(separator)) + widths[column]
            }
        }
    }


    /// Styles whole lines from `start` (a line start) through `end`, or to
    /// the end of the document when `end` is nil.
    private func restyle(_ textStorage: NSTextStorage, from start: Int, to end: Int?) {
        guard !isHighlighting else { return }
        isHighlighting = true
        defer { isHighlighting = false }

        let family = Theme.fontFamily, fontSize = Theme.fontSize
        if style?.family != family || style?.fontSize != fontSize {
            style = Style(family: family, fontSize: fontSize)
        }
        guard let style else { return }
        let text = textStorage.string as NSString
        // An embedded quote's card is one attribute run over the whole
        // block, so a partial pass always takes in every quote it touches.
        var start = start, end = end
        if let lineEnd = end {
            if let run = EmbeddedQuote.quoteRun(containing: start, in: text) { start = min(start, run.location) }
            if lineEnd > start, let run = EmbeddedQuote.quoteRun(containing: lineEnd - 1, in: text) {
                end = max(lineEnd, NSMaxRange(run))
            }
            // So is a table: its columns are as wide as its widest cells.
            // The table there now and the one styled before both count, as
            // an edit can make or break one.
            for location in [start, max(start, (end ?? start) - 1)] {
                for extent in tableExtents(around: location, in: textStorage) {
                    start = min(start, extent.location)
                    end = max(end ?? 0, NSMaxRange(extent))
                }
            }
        }
        cardCache = nil
        tableCache = nil
        styledTables = []
        defer { cardCache = nil; tableCache = nil; styledTables = [] }

        textStorage.beginEditing()
        var code = start > 0
            ? CodeState(attributeValue: textStorage.attribute(.mdCodeBlock, at: start - 1, effectiveRange: nil))
            : nil
        var lineStart = start
        while lineStart < text.length {
            let lineRange = text.lineRange(for: NSRange(location: lineStart, length: 0))
            let previous = end == nil ? nil
                : CodeState(attributeValue: textStorage.attribute(.mdCodeBlock, at: NSMaxRange(lineRange) - 1,
                                                                  effectiveRange: nil))
            textStorage.setAttributes(style.baseAttributes, range: lineRange)
            highlightLine(textStorage, text: text, lineRange: lineRange, code: &code, style: style)
            if let code { textStorage.addAttribute(.mdCodeBlock, value: code.attributeValue, range: lineRange) }
            lineStart = NSMaxRange(lineRange)
            // A table is laid out whole, so every row of one styled is too.
            if let end, lineStart >= end, code == previous,
               !styledTables.contains(where: { NSMaxRange($0.table.range) > lineStart }) { break }
        }

        let styled = NSRange(location: start, length: lineStart - start)
        textStorage.enumerateAttribute(.mdMarker, in: styled) { value, range, _ in
            guard value != nil else { return }
            textStorage.addAttribute(.font, value: style.concealedFont, range: range)
        }
        // A task's concealed syntax ends in a space at full size (kerned to
        // the box's width), so the line keeps its height and baseline even
        // with no text yet.
        textStorage.enumerateAttribute(.mdTask, in: styled) { value, range, _ in
            guard value != nil, range.length > 0 else { return }
            textStorage.addAttribute(.font, value: style.baseFont, range: NSRange(location: NSMaxRange(range) - 1, length: 1))
        }
        // Columns are measured once every cell has its final fonts.
        for table in styledTables { layOutTable(table, in: textStorage, style: style) }
        textStorage.endEditing()
    }

    private func highlightLine(_ ts: NSTextStorage, text: NSString, lineRange: NSRange,
                               code: inout CodeState?, style: Style) {
        let line = text.substring(with: lineRange)
        let localRange = NSRange(location: 0, length: (line as NSString).length)
        func global(_ r: NSRange) -> NSRange { NSRange(location: lineRange.location + r.location, length: r.length) }
        func mark(_ r: NSRange) { ts.addAttribute(.mdMarker, value: true, range: r) }

        let monoFont = style.monoFont
        let codeStyle = style.codeParagraph
        if let fence = Self.fence.firstMatch(in: line, range: localRange) {
            if code == nil {
                // An unlabeled block is guessed from its first line, which an
                // incremental pass reaches only by restyling this one too.
                let info = (line as NSString).substring(from: NSMaxRange(fence.range))
                code = CodeState(language: CodeLanguage(info: info) ?? {
                    guard NSMaxRange(lineRange) < text.length else { return .plain }
                    let next = text.substring(with: text.lineRange(for: NSRange(location: NSMaxRange(lineRange), length: 0)))
                    return Self.fence.firstMatch(in: next, range: NSRange(location: 0, length: (next as NSString).length)) == nil
                        ? CodeLanguage.guess(firstLine: next) : .plain
                }())
            } else {
                code = nil
            }
            ts.addAttributes([.font: monoFont, .foregroundColor: Theme.dim,
                              .backgroundColor: Theme.codeBlockBackground,
                              .paragraphStyle: codeStyle], range: lineRange)
            return
        }
        if var state = code {
            ts.addAttributes([.font: monoFont, .foregroundColor: Theme.code,
                              .backgroundColor: Theme.codeBlockBackground,
                              .paragraphStyle: codeStyle], range: lineRange)
            CodeSyntax.tokenize(line, state: &state) { token, range in
                ts.addAttribute(.foregroundColor, value: style.syntax[token], range: global(range))
            }
            code = state
            return
        }

        // Image embeds: the syntax line conceals entirely and the layout
        // manager draws the image in the (heightened) line fragment.
        for (regex, pathGroup) in [(Self.imageEmbed, 2), (Self.wikiImageEmbed, 1)] {
            guard let m = regex.firstMatch(in: line, range: localRange) else { continue }
            let path = (line as NSString).substring(with: m.range(at: pathGroup))
            switch embedState(path: path) {
            case .loaded(let embed):
                let style = NSMutableParagraphStyle()
                style.minimumLineHeight = embed.size.height + 12
                ts.addAttributes([
                    .paragraphStyle: style,
                    .foregroundColor: Theme.dim,
                    .mdImage: embed,
                ], range: lineRange)
                mark(global(m.range))
            case .pending, .failed:
                // Loading, or missing file: keep the syntax visible but
                // dimmed (a broken path can then be seen and fixed).
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: lineRange)
            }
            return
        }

        // Embedded quotes draw as a card; their body text still takes the
        // inline rules below, but not the plain blockquote styling.
        var inCard = false
        var cardBlock: EmbeddedQuote.Block?
        if line.hasPrefix(">") || line.first?.isWhitespace == true,
           let (block, card, revealed) = quoteCard(at: lineRange, text: text, style: style) {
            if styleQuoteCardLine(ts, line: line, lineRange: lineRange, block: block, card: card,
                                  revealed: revealed, style: style) { return }
            inCard = true
            // A revealed card shows its tables as source, like the rest of it.
            if !revealed { cardBlock = block }
        }

        // Table rows: the pipes conceal, and the layout pass aligns cells.
        if !inCard || cardBlock != nil,
           let (table, row) = tableRow(at: lineRange, text: text, quoted: inCard,
                                       limit: cardBlock?.attribution.line.location) {
            if styleTableRow(ts, row: row, table: table, text: text, style: style) { return }
        }

        // Block-level rules.
        let previousLineIsList: Bool = {
            guard lineRange.location > 0 else { return false }
            let previousRange = text.lineRange(for: NSRange(location: lineRange.location - 1, length: 0))
            let previous = text.substring(with: previousRange)
            let range = NSRange(location: 0, length: (previous as NSString).length)
            return TaskList.item(in: previous) != nil
                || bullet.firstMatch(in: previous, range: range) != nil
                || ordered.firstMatch(in: previous, range: range) != nil
        }()
        let listSpacing = previousLineIsList ? style.fontSize * 0.18 : 0
        /// A checked task's text, dimmed and struck through once the inline
        /// rules have had their say.
        var checkedContent: NSRange?
        defer {
            if let checkedContent {
                ts.addAttributes([.foregroundColor: style.checkedText,
                                  .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                  .strikethroughColor: style.checkedText], range: checkedContent)
            }
        }
        if let m = heading.firstMatch(in: line, range: localRange) {
            let level = m.range(at: 1).length
            var attributes: [NSAttributedString.Key: Any] = [
                .font: style.headingFonts[min(level, 4) - 1],
                .strokeWidth: -3.0,
                .paragraphStyle: style.headingParagraph,
            ]
            if let color = style.headingColor { attributes[.foregroundColor] = color }
            ts.addAttributes(attributes, range: lineRange)
            let prefix = NSRange(location: lineRange.location, length: level + 1)
            ts.addAttributes([.foregroundColor: Theme.dim, .strokeWidth: 0.0], range: prefix)
            mark(prefix)
        }
        if rule.firstMatch(in: line, range: localRange) != nil, line.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 {
            ts.addAttribute(.foregroundColor, value: Theme.dim, range: lineRange)
            return
        }
        if inCard {
            // Styled with its card.
        } else if let m = quote.firstMatch(in: line, range: localRange) {
            if let color = style.quote { ts.addAttribute(.foregroundColor, value: color, range: lineRange) }
            ts.addAttribute(.foregroundColor, value: Theme.dim, range: global(m.range))
            ts.addAttribute(.paragraphStyle, value: style.hangingIndent(prefix: (line as NSString).substring(with: m.range)), range: lineRange)
            widenMarkerGap(ts, markerRange: global(m.range), style: style)
        } else if let item = TaskList.item(in: line) {
            // The marker and checkbox syntax conceal; the layout manager
            // draws a box over them, and the space after `]` is kerned to
            // make room for it.
            let syntax = global(item.syntax)
            mark(syntax)
            ts.addAttribute(.mdTask, value: style.taskBox(checked: item.checked), range: syntax)
            let concealed = ((line as NSString).substring(with: NSRange(location: item.syntax.location, length: item.syntax.length - 1))
                as NSString).size(withAttributes: [.font: style.concealedFont]).width
            ts.addAttribute(.kern, value: style.taskTextOffset - concealed - style.spaceWidth,
                            range: NSRange(location: NSMaxRange(syntax) - 1, length: 1))
            ts.addAttribute(.paragraphStyle,
                            value: style.taskIndent(indent: (line as NSString).substring(with: item.indent), spacingBefore: listSpacing),
                            range: lineRange)
            var contentEnd = NSMaxRange(lineRange)
            while contentEnd > NSMaxRange(syntax), [0x0A, 0x0D].contains(text.character(at: contentEnd - 1)) { contentEnd -= 1 }
            if item.checked, contentEnd > NSMaxRange(syntax) {
                checkedContent = NSRange(location: NSMaxRange(syntax), length: contentEnd - NSMaxRange(syntax))
            }
        } else if let m = bullet.firstMatch(in: line, range: localRange) {
            if let color = style.listMarker { ts.addAttribute(.foregroundColor, value: color, range: global(m.range)) }
            ts.addAttribute(.paragraphStyle, value: style.hangingIndent(prefix: (line as NSString).substring(with: m.range), spacingBefore: listSpacing), range: lineRange)
            substituteBulletGlyph(ts, markerRange: global(m.range(at: 2)), style: style)
            widenMarkerGap(ts, markerRange: global(m.range), style: style)
        } else if let m = ordered.firstMatch(in: line, range: localRange) {
            if let color = style.listMarker { ts.addAttribute(.foregroundColor, value: color, range: global(m.range)) }
            ts.addAttribute(.paragraphStyle, value: style.hangingIndent(prefix: (line as NSString).substring(with: m.range), spacingBefore: listSpacing), range: lineRange)
            widenMarkerGap(ts, markerRange: global(m.range), style: style)
        }

        // Inline rules.
        Self.inlineCode.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m else { return }
            let r = global(m.range)
            ts.addAttributes([.font: monoFont, .backgroundColor: Theme.codeBackground], range: r)
            if let color = style.codeAmber { ts.addAttribute(.foregroundColor, value: color, range: r) }
            let open = NSRange(location: r.location, length: 1)
            let close = NSRange(location: NSMaxRange(r) - 1, length: 1)
            for tick in [open, close] {
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: tick)
                mark(tick)
            }
        }
        // Triple delimiters are bold+italic in one span; handled first, and
        // excluded below so the two-star rule can't half-match inside them.
        var tripleRanges: [NSRange] = []
        Self.boldItalicText.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m else { return }
            tripleRanges.append(m.range)
            let r = global(m.range)
            let (biFont, syntheticBold, syntheticItalic) = style.boldItalic
            ts.addAttribute(.font, value: biFont, range: r)
            if let color = style.boldColor { ts.addAttribute(.foregroundColor, value: color, range: r) }
            if syntheticBold { ts.addAttribute(.strokeWidth, value: -3.0, range: r) }
            if syntheticItalic { ts.addAttribute(.obliqueness, value: 0.18, range: r) }
            let dLen = m.range(at: 1).length
            let open = NSRange(location: r.location, length: dLen)
            let close = NSRange(location: NSMaxRange(r) - dLen, length: dLen)
            for delim in [open, close] {
                ts.addAttributes([.foregroundColor: Theme.dim, .obliqueness: 0.0, .strokeWidth: 0.0], range: delim)
                mark(delim)
            }
        }
        func insideTriple(_ range: NSRange) -> Bool {
            tripleRanges.contains { NSIntersectionRange($0, range).length > 0 }
        }
        var boldMarkerRanges: [NSRange] = []
        Self.boldText.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m, !insideTriple(m.range) else { return }
            let r = global(m.range)
            // White and genuinely bold (synthetic stroke when the family
            // has no bold face, e.g. Classic Console Neue).
            let (boldFont, synthetic) = style.bold
            ts.addAttribute(.font, value: boldFont, range: r)
            if let color = style.boldColor { ts.addAttribute(.foregroundColor, value: color, range: r) }
            if synthetic { ts.addAttribute(.strokeWidth, value: -3.0, range: r) }
            let dLen = m.range(at: 1).length
            let open = NSRange(location: r.location, length: dLen)
            let close = NSRange(location: NSMaxRange(r) - dLen, length: dLen)
            boldMarkerRanges.append(NSRange(location: m.range.location, length: dLen))
            boldMarkerRanges.append(NSRange(location: NSMaxRange(m.range) - dLen, length: dLen))
            for delim in [open, close] {
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: delim)
                mark(delim)
            }
        }
        for m in Self.validItalicMatches(in: line, range: localRange,
                                         blockedByBoldMarkers: boldMarkerRanges) {
            guard !insideTriple(m.range) else { continue }
            let r = global(m.range)
            let delimiterLength = m.range(at: 1).length
            let open = NSRange(location: r.location, length: delimiterLength)
            let close = NSRange(location: NSMaxRange(r) - delimiterLength, length: delimiterLength)
            // Real italic face when the family has one; slant otherwise.
            if let color = style.italicColor { ts.addAttribute(.foregroundColor, value: color, range: r) }
            let (italicFont, synthetic) = style.italic
            if synthetic {
                ts.addAttribute(.obliqueness, value: 0.18, range: r)
            } else {
                ts.addAttribute(.font, value: italicFont, range: r)
            }
            for delim in [open, close] {
                ts.addAttributes([.foregroundColor: Theme.dim, .obliqueness: 0.0], range: delim)
                mark(delim)
            }
        }
        let codeRanges = Self.inlineCode.matches(in: line, range: localRange).map(\.range)
        func insideCode(_ r: NSRange) -> Bool {
            codeRanges.contains { NSIntersectionRange($0, r).length > 0 }
        }
        let linkRanges = Self.linkText.matches(in: line, range: localRange).map(\.range)
        Self.linkText.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m, !insideCode(m.range) else { return }
            let r = global(m.range)
            let textRange = global(m.range(at: 1))
            let destination = (line as NSString).substring(with: m.range(at: 2))
            ts.addAttribute(.foregroundColor, value: Theme.dim, range: r)
            ts.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: textRange)
            if let color = style.link { ts.addAttribute(.foregroundColor, value: color, range: textRange) }
            // Every link is clickable; the window decides whether the
            // destination is a file, an in-document anchor, or a URL.
            if !destination.isEmpty, textRange.length > 0 {
                ts.addAttribute(.fileReference, value: destination, range: textRange)
            }
            let label = (line as NSString).substring(with: m.range(at: 1))
            if label.hasPrefix("@") {
                let (font, synthetic) = style.bold
                ts.addAttributes([
                    .font: font, .foregroundColor: NSColor(hex: 0x4169E1),
                    .underlineStyle: 0,
                ], range: textRange)
                if synthetic { ts.addAttribute(.strokeWidth, value: -3.0, range: textRange) }
                // Markdown escapes in filenames remain in the source only.
                Self.labelEscape.enumerateMatches(in: label, range: NSRange(location: 0, length: (label as NSString).length)) { match, _, _ in
                    if let match { mark(NSRange(location: textRange.location + match.range.location, length: 1)) }
                }
            }
            // Hide "[", then "](url)".
            mark(NSRange(location: r.location, length: 1))
            mark(NSRange(location: NSMaxRange(textRange), length: NSMaxRange(r) - NSMaxRange(textRange)))
        }
        // Obsidian wiki links. The visible run is the alias when one is
        // given, the target otherwise; the brackets conceal like any other
        // syntax. Targets that name nothing in the workspace read as broken
        // instead of pretending to be navigable.
        Self.wikiLink.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m, !insideCode(m.range) else { return }
            let r = global(m.range)
            let target = (line as NSString).substring(with: m.range(at: 1))
            let alias = m.range(at: 2)
            let visible = alias.location == NSNotFound ? global(m.range(at: 1)) : global(alias)
            let resolved = self.resolveWikiLink.map { $0(target) != nil } ?? true
            ts.addAttribute(.foregroundColor, value: Theme.dim, range: r)
            if resolved {
                if let color = style.link { ts.addAttribute(.foregroundColor, value: color, range: visible) }
                ts.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: visible)
                ts.addAttribute(.wikiReference, value: target, range: visible)
            } else {
                ts.addAttributes([
                    .foregroundColor: (style.link ?? Theme.foreground).withAlphaComponent(0.45),
                    .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                ], range: visible)
            }
            // Hide "[[" (plus "target|" when aliased), then "]]".
            mark(NSRange(location: r.location, length: visible.location - r.location))
            mark(NSRange(location: NSMaxRange(visible), length: NSMaxRange(r) - NSMaxRange(visible)))
        }
        // Bare URLs, the way GitHub auto-links them.
        Self.autoLink.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m, !insideCode(m.range) else { return }
            let bracketed = m.range(at: 1)
            let inner = bracketed.location == NSNotFound ? m.range(at: 2) : bracketed
            guard inner.location != NSNotFound,
                  !linkRanges.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) else { return }
            let r = global(inner)
            if let color = style.link { ts.addAttribute(.foregroundColor, value: color, range: r) }
            ts.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .fileReference: (line as NSString).substring(with: inner),
            ], range: r)
            if bracketed.location != NSNotFound {
                mark(NSRange(location: global(m.range).location, length: 1))
                mark(NSRange(location: NSMaxRange(r), length: 1))
            }
        }
        // Applied last so an explicit color wins inside bold/italic runs.
        Self.colorSpan.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m else { return }
            let r = global(m.range)
            let contentRange = global(m.range(at: 2))
            if let color = NSColor(hexString: (line as NSString).substring(with: m.range(at: 1))) {
                ts.addAttribute(.foregroundColor, value: color, range: contentRange)
            }
            let openTag = NSRange(location: r.location, length: contentRange.location - r.location)
            let closeTag = NSRange(location: NSMaxRange(contentRange), length: NSMaxRange(r) - NSMaxRange(contentRange))
            for tag in [openTag, closeTag] {
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: tag)
                mark(tag)
            }
        }
        // The muted palette choice is the normal prose color at half alpha.
        // Keep it separate from a fixed hex color so it continues to follow
        // the theme's foreground color.
        Self.halfOpacitySpan.enumerateMatches(in: line, range: localRange) { m, _, _ in
            guard let m else { return }
            let r = global(m.range)
            let contentRange = global(m.range(at: 1))
            ts.addAttribute(.foregroundColor, value: Theme.foreground.withAlphaComponent(0.5),
                            range: contentRange)
            let openTag = NSRange(location: r.location, length: contentRange.location - r.location)
            let closeTag = NSRange(location: NSMaxRange(contentRange), length: NSMaxRange(r) - NSMaxRange(contentRange))
            for tag in [openTag, closeTag] {
                ts.addAttribute(.foregroundColor, value: Theme.dim, range: tag)
                mark(tag)
            }
        }
    }
}
