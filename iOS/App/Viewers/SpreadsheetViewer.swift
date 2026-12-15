import SwiftUI
import UIKit
import CatalogCore

/// Spreadsheets: CSV and TSV (`CatalogCore.DelimitedText`) and Excel
/// workbooks (`CatalogCore.XLSXReader`, with a sheet picker), read-only,
/// in a virtualised grid: only the visible cells exist, so 100k rows
/// scroll smoothly. The header row and the row numbers stay put while the
/// grid scrolls both ways (sideways scrolling is the grid's, not the
/// section pager's or the back gesture's). Tap a cell to see all of it.
/// Numbers and legacy .xls files go to the document viewer (Quick Look).
struct SpreadsheetViewer: FileViewer {
    static let identifier = "spreadsheet"
    static let kinds: Set<FileKind> = [.spreadsheet]
    static let delimitedExtensions: Set<String> = ["csv", "tsv", "tab"]
    static let workbookExtensions: Set<String> = ["xlsx", "xlsm"]

    static func canOpen(_ file: OpenedFile) -> Bool {
        let ext = file.url.pathExtension.lowercased()
        return delimitedExtensions.contains(ext) || workbookExtensions.contains(ext)
    }

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(SpreadsheetFileView(file: file))
    }
}

/// What the grid shows: the cells, whether the first row is a header
/// (CSV) or columns are lettered (Excel), and measured column widths.
struct SheetPresentation: @unchecked Sendable {
    var grid: TableGrid
    var firstRowIsHeader: Bool
    var columnWidths: [CGFloat]
    var rowNumberWidth: CGFloat

    var dataRowCount: Int { max(0, grid.rowCount - (firstRowIsHeader ? 1 : 0)) }

    func header(_ column: Int) -> String {
        firstRowIsHeader ? grid[0, column] : TableGrid.columnName(column)
    }

    func cell(_ row: Int, _ column: Int) -> String {
        grid[row + (firstRowIsHeader ? 1 : 0), column]
    }

    /// Cell reference for the status bar ("C12", counting like the grid's row numbers).
    func reference(_ row: Int, _ column: Int) -> String { TableGrid.columnName(column) + "\(row + 1)" }

    static let cellFont = UIFont.systemFont(ofSize: 15)
    static let headerFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
    static let numberFont = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    init(grid: TableGrid, firstRowIsHeader: Bool) {
        self.grid = grid
        self.firstRowIsHeader = firstRowIsHeader
        // Widths from the header and the first rows, within bounds.
        let sample = min(grid.rowCount, 300)
        var widths = [CGFloat](repeating: 64, count: max(grid.columnCount, 1))
        for column in 0..<grid.columnCount {
            let title = firstRowIsHeader ? grid[0, column] : TableGrid.columnName(column)
            var width = (title as NSString).size(withAttributes: [.font: Self.headerFont]).width
            for row in 0..<sample {
                let text = grid[row, column]
                guard !text.isEmpty else { continue }
                let line = text.count > 80 ? String(text.prefix(80)) : text
                width = max(width, (line as NSString).size(withAttributes: [.font: Self.cellFont]).width)
                if width >= 260 { break }
            }
            widths[column] = min(max(ceil(width) + 24, 56), 280)
        }
        columnWidths = widths
        let digits = String(max(grid.rowCount, 1)).count
        rowNumberWidth = max(36, CGFloat(digits) * 8 + 18)
    }
}

struct SpreadsheetFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var watcher: FileVersionWatcher
    @State private var sheets: [XLSXReader.Sheet] = []
    @State private var sheetIndex = 0
    @State private var presentation: SheetPresentation?
    @State private var failure: String?
    @State private var selected: (row: Int, column: Int)?

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    private var isWorkbook: Bool { SpreadsheetViewer.workbookExtensions.contains(file.url.pathExtension.lowercased()) }

    var body: some View {
        ZStack {
            if let presentation {
                SheetGridView(presentation: presentation, theme: theme) { row, column in
                    selected = row.map { ($0, column ?? 0) }
                }
                .ignoresSafeArea(edges: .bottom)
                .accessibilityIdentifier("spreadsheet.grid")
            } else if let failure {
                ContentUnavailableView("Can’t Open This Spreadsheet", systemImage: "tablecells", description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .overlay(alignment: .bottom) { if presentation != nil { bottomBar } }
        .watching(watcher)
        .task(id: LoadKey(version: watcher.version, sheet: sheetIndex)) { await load() }
    }

    struct LoadKey: Equatable { let version: Int; let sheet: Int }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 8) {
            if let selected, let presentation {
                let value = presentation.cell(selected.row, selected.column)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(presentation.reference(selected.row, selected.column))
                        .font(theme.interface(.footnote, weight: .semibold)).foregroundStyle(theme.secondary)
                    Text(value.isEmpty ? "Empty" : value)
                        .font(theme.interface(.callout)).foregroundStyle(value.isEmpty ? theme.dim : theme.foreground)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("spreadsheet.cellValue")
                    Button { UIPasteboard.general.string = value } label: { Image(systemName: "doc.on.doc") }
                        .accessibilityLabel("Copy")
                    Button { self.selected = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 12)
            }
            HStack(spacing: 10) {
                if sheets.count > 1 {
                    Menu {
                        Picker("Sheet", selection: $sheetIndex) {
                            ForEach(sheets.indices, id: \.self) { Text(sheets[$0].name).tag($0) }
                        }
                    } label: {
                        Label(sheets[sheetIndex].name, systemImage: "rectangle.stack").font(theme.interface(.footnote, weight: .semibold))
                    }
                    .accessibilityIdentifier("spreadsheet.sheets")
                }
                if let presentation {
                    Text(summary(presentation)).font(theme.interface(.footnote)).foregroundStyle(theme.secondary).monospacedDigit()
                        .accessibilityIdentifier("viewer.metadata")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
        }
        .padding(.bottom, 10)
    }

    private func summary(_ presentation: SheetPresentation) -> String {
        let rows = presentation.dataRowCount, columns = presentation.grid.columnCount
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        var text = "\(numbers.string(from: NSNumber(value: rows)) ?? "\(rows)") row\(rows == 1 ? "" : "s") × \(columns) column\(columns == 1 ? "" : "s")"
        if presentation.grid.truncated { text += " (first rows only)" }
        return text
    }

    private func load() async {
        let url = file.url
        let workbook = isWorkbook
        let index = sheetIndex
        let result = await Task.detached(priority: .userInitiated) { () -> Result<([XLSXReader.Sheet], SheetPresentation), Error> in
            Result {
                let data = try CoordinatedFiles.read(url)
                if workbook {
                    let reader = try XLSXReader(data: data)
                    guard !reader.sheets.isEmpty else { throw XLSXReader.Failure.damaged("it has no sheets") }
                    let sheet = reader.sheets[min(index, reader.sheets.count - 1)]
                    return (reader.sheets, SheetPresentation(grid: try reader.grid(sheet), firstRowIsHeader: false))
                }
                let parsed = DelimitedText.parse(data, fileExtension: url.pathExtension)
                return ([], SheetPresentation(grid: parsed.grid, firstRowIsHeader: parsed.grid.rowCount > 1))
            }
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let (sheets, presentation)):
            self.sheets = sheets
            if sheetIndex >= max(sheets.count, 1) { sheetIndex = 0 }
            self.presentation = presentation
            failure = nil
            selected = nil
        case .failure(let error):
            presentation = nil
            failure = (error as? XLSXReader.Failure)?.description ?? (error as? ZipArchive.Failure)?.description ?? error.localizedDescription
        }
    }
}

// MARK: - Grid

struct SheetGridView: UIViewRepresentable {
    let presentation: SheetPresentation
    let theme: AppTheme
    let onSelect: (Int?, Int?) -> Void

    func makeCoordinator() -> SheetGridSource { SheetGridSource() }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = SheetGridLayout()
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.isDirectionalLockEnabled = true
        view.alwaysBounceVertical = true
        view.alwaysBounceHorizontal = false
        view.contentInsetAdjustmentBehavior = .always
        view.register(SheetCell.self, forCellWithReuseIdentifier: SheetCell.reuse)
        for kind in [SheetGridLayout.headerKind, SheetGridLayout.rowNumberKind, SheetGridLayout.cornerKind] {
            view.register(SheetCell.self, forSupplementaryViewOfKind: kind, withReuseIdentifier: SheetCell.reuse)
        }
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.contentInset.bottom = 70
        context.coordinator.update(presentation, theme: theme, onSelect: onSelect, in: view)
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        context.coordinator.update(presentation, theme: theme, onSelect: onSelect, in: view)
    }
}

final class SheetGridSource: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
    private var presentation: SheetPresentation?
    private var theme: AppTheme?
    private var onSelect: ((Int?, Int?) -> Void)?
    private var shown: (TableGrid, AppTheme)?

    func update(_ presentation: SheetPresentation, theme: AppTheme, onSelect: @escaping (Int?, Int?) -> Void, in view: UICollectionView) {
        self.onSelect = onSelect
        if let shown, shown.0 == presentation.grid, shown.1 == theme { return }
        let sameGrid = shown?.0 == presentation.grid
        shown = (presentation.grid, theme)
        self.presentation = presentation
        self.theme = theme
        (view.collectionViewLayout as? SheetGridLayout)?.presentation = presentation
        view.collectionViewLayout.invalidateLayout()
        view.reloadData()
        if !sameGrid { view.setContentOffset(CGPoint(x: -view.adjustedContentInset.left, y: -view.adjustedContentInset.top), animated: false) }
    }

    var columns: Int { max(presentation?.grid.columnCount ?? 0, 1) }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        guard let presentation, presentation.grid.columnCount > 0 else { return 0 }
        return presentation.dataRowCount * presentation.grid.columnCount
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SheetCell.reuse, for: indexPath) as! SheetCell
        if let presentation, let theme {
            let row = indexPath.item / columns, column = indexPath.item % columns
            let text = presentation.cell(row, column)
            cell.configure(text, style: .cell(alternate: row % 2 == 1, numeric: Self.isNumeric(text)), theme: theme)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let cell = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: SheetCell.reuse, for: indexPath) as! SheetCell
        guard let presentation, let theme else { return cell }
        switch kind {
        case SheetGridLayout.headerKind: cell.configure(presentation.header(indexPath.item), style: .header, theme: theme)
        case SheetGridLayout.rowNumberKind: cell.configure("\(indexPath.item + 1)", style: .rowNumber, theme: theme)
        default: cell.configure("", style: .corner, theme: theme)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onSelect?(indexPath.item / columns, indexPath.item % columns)
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        if collectionView.indexPathsForSelectedItems?.isEmpty ?? true { onSelect?(nil, nil) }
    }

    static func isNumeric(_ text: String) -> Bool {
        guard let first = text.utf8.first, text.utf8.count < 40 else { return false }
        guard (first >= 48 && first <= 57) || first == 45 || first == 46 || first == 43 || first == 36 else { return false }
        return Double(text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "$%+ "))) != nil
    }
}

/// A grid layout that computes only what's visible: uniform rows, measured
/// columns (found by binary search), a header row pinned to the top and
/// row numbers pinned to the left, and a corner over both.
final class SheetGridLayout: UICollectionViewLayout {
    static let headerKind = "sheet.header"
    static let rowNumberKind = "sheet.rowNumber"
    static let cornerKind = "sheet.corner"
    static let rowHeight: CGFloat = 34
    static let headerHeight: CGFloat = 36

    var presentation: SheetPresentation? {
        didSet { offsets = nil }
    }
    /// Each column's left edge, after the row numbers; one extra for the end.
    private var offsets: [CGFloat]?

    private var columnOffsets: [CGFloat] {
        if let offsets { return offsets }
        var result: [CGFloat] = [presentation?.rowNumberWidth ?? 0]
        for width in presentation?.columnWidths.prefix(presentation?.grid.columnCount ?? 0) ?? [] { result.append(result.last! + width) }
        offsets = result
        return result
    }

    private var rows: Int { presentation?.dataRowCount ?? 0 }
    private var columns: Int { presentation?.grid.columnCount ?? 0 }

    override var collectionViewContentSize: CGSize {
        CGSize(width: columnOffsets.last ?? 0, height: Self.headerHeight + CGFloat(rows) * Self.rowHeight)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }

    /// The visible area in content coordinates, below the pinned header and right of the numbers.
    private var pinnedOrigin: CGPoint {
        guard let view = collectionView else { return .zero }
        return CGPoint(x: view.contentOffset.x + view.adjustedContentInset.left, y: view.contentOffset.y + view.adjustedContentInset.top)
    }

    private func columnRange(_ rect: CGRect) -> Range<Int> {
        let offsets = columnOffsets
        guard columns > 0 else { return 0..<0 }
        func index(atX x: CGFloat) -> Int {
            var low = 0, high = columns - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if offsets[mid] <= x { low = mid } else { high = mid - 1 }
            }
            return low
        }
        return index(atX: rect.minX)..<(index(atX: rect.maxX) + 1)
    }

    private func rowRange(_ rect: CGRect) -> Range<Int> {
        guard rows > 0 else { return 0..<0 }
        let first = max(0, Int((rect.minY - Self.headerHeight) / Self.rowHeight))
        let last = min(rows - 1, Int((rect.maxY - Self.headerHeight) / Self.rowHeight))
        return first <= last ? first..<(last + 1) : 0..<0
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard presentation != nil, columns > 0 else { return [] }
        var result: [UICollectionViewLayoutAttributes] = []
        let visibleColumns = columnRange(rect), visibleRows = rowRange(rect)
        for row in visibleRows {
            for column in visibleColumns {
                if let attributes = layoutAttributesForItem(at: IndexPath(item: row * columns + column, section: 0)) { result.append(attributes) }
            }
        }
        for column in visibleColumns {
            if let attributes = layoutAttributesForSupplementaryView(ofKind: Self.headerKind, at: IndexPath(item: column, section: 0)) { result.append(attributes) }
        }
        for row in visibleRows {
            if let attributes = layoutAttributesForSupplementaryView(ofKind: Self.rowNumberKind, at: IndexPath(item: row, section: 0)) { result.append(attributes) }
        }
        if let corner = layoutAttributesForSupplementaryView(ofKind: Self.cornerKind, at: IndexPath(item: 0, section: 0)) { result.append(corner) }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard columns > 0 else { return nil }
        let row = indexPath.item / columns, column = indexPath.item % columns
        let offsets = columnOffsets
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = CGRect(x: offsets[column], y: Self.headerHeight + CGFloat(row) * Self.rowHeight,
                                  width: offsets[column + 1] - offsets[column], height: Self.rowHeight)
        return attributes
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: String, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: indexPath)
        let pinned = pinnedOrigin
        let offsets = columnOffsets
        let numberWidth = presentation?.rowNumberWidth ?? 0
        switch kind {
        case Self.headerKind:
            guard indexPath.item < columns else { return nil }
            attributes.frame = CGRect(x: offsets[indexPath.item], y: max(0, pinned.y), width: offsets[indexPath.item + 1] - offsets[indexPath.item], height: Self.headerHeight)
            attributes.zIndex = 2
        case Self.rowNumberKind:
            attributes.frame = CGRect(x: max(0, pinned.x), y: Self.headerHeight + CGFloat(indexPath.item) * Self.rowHeight, width: numberWidth, height: Self.rowHeight)
            attributes.zIndex = 1
        default:
            attributes.frame = CGRect(x: max(0, pinned.x), y: max(0, pinned.y), width: numberWidth, height: Self.headerHeight)
            attributes.zIndex = 3
        }
        return attributes
    }
}

final class SheetCell: UICollectionViewCell {
    static let reuse = "cell"
    enum Style: Equatable { case cell(alternate: Bool, numeric: Bool), header, rowNumber, corner }

    private let label = UILabel()
    private let right = UIView()
    private let bottom = UIView()
    private var style: Style = .corner
    private var theme: AppTheme?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingTail
        contentView.addSubview(label)
        contentView.addSubview(right)
        contentView.addSubview(bottom)
        selectedBackgroundView = UIView()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unused") }

    func configure(_ text: String, style: Style, theme: AppTheme) {
        // Line breaks show as spaces in a one-line cell.
        label.text = text.contains(where: \.isNewline) ? text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ") : text
        self.style = style
        self.theme = theme
        let palette = theme.palette
        let hairline = UIColor(Color(palette.wash.opacity(palette.isDark ? 0.16 : 0.14)))
        right.backgroundColor = hairline
        bottom.backgroundColor = hairline
        selectedBackgroundView?.backgroundColor = UIColor(theme.accent.opacity(0.22))
        switch style {
        case .cell(let alternate, let numeric):
            label.font = SheetPresentation.cellFont
            label.textColor = UIColor(theme.foreground)
            label.textAlignment = numeric ? .right : .left
            contentView.backgroundColor = alternate ? UIColor(Color(palette.wash.opacity(palette.isDark ? 0.035 : 0.025))) : .clear
        case .header:
            label.font = SheetPresentation.headerFont
            label.textColor = UIColor(theme.heading)
            label.textAlignment = .left
            contentView.backgroundColor = Self.solidFill(theme, strength: 1)
        case .rowNumber, .corner:
            label.font = SheetPresentation.numberFont
            label.textColor = UIColor(theme.secondary)
            label.textAlignment = .right
            contentView.backgroundColor = Self.solidFill(theme, strength: style == .corner ? 1 : 0.6)
        }
        accessibilityLabel = text
        isAccessibilityElement = true
        setNeedsLayout()
    }

    /// Pinned cells cover what scrolls under them, so they're opaque: the
    /// theme's background with a little of its wash.
    static func solidFill(_ theme: AppTheme, strength: Double) -> UIColor {
        let p = theme.palette
        let mix = (p.isDark ? 0.08 : 0.05) * strength
        let base = p.background, wash = p.wash
        return UIColor(red: base.red + (wash.red - base.red) * mix, green: base.green + (wash.green - base.green) * mix,
                       blue: base.blue + (wash.blue - base.blue) * mix, alpha: 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        label.frame = bounds.insetBy(dx: 10, dy: 0)
        let scale = 1 / max(traitCollection.displayScale, 1)
        right.frame = CGRect(x: bounds.maxX - scale, y: 0, width: scale, height: bounds.height)
        bottom.frame = CGRect(x: 0, y: bounds.maxY - scale, width: bounds.width, height: scale)
    }
}
