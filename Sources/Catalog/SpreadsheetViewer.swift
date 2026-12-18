import AppKit

/// A spreadsheet's tab: CSV, TSV and Excel workbooks in a native grid,
/// read-only. The file is read off the main thread (a large CSV shows its
/// first rows at once and the rest as they're indexed; see `DelimitedIndex`),
/// and only the cells on screen are ever decoded or drawn: `NSTableView`
/// recycles a handful of light, self-drawing cell views, so 100,000 rows of
/// dozens of columns scroll as smoothly as a dozen.
///
/// The header stays put; rows are numbered (a workbook's own numbers);
/// columns resize; clicking a header sorts the view (the file is never
/// changed); a click picks a cell, ⌘C copies it (or the selected rows, as
/// tab-separated text), a double-click shows its whole text to select; ⌘F
/// finds across every cell. Numbers are right-aligned. A workbook's sheets
/// are tabs above the grid. A glass button opens the file in Numbers or
/// Excel (see `DocumentApps`). A workbook Catalog can't read shows through
/// Quick Look instead (`DocumentPane`).
///
/// The file is watched, and shown again only when its version changes
/// (`DocumentFile.Version`): an edit from the assistant's table tools, or
/// from Numbers alongside, appears in place, keeping the sheet, sort and
/// scroll position. Hand editing of cells is not here yet.
final class SpreadsheetPane: NSView, ThemeRefreshing, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum State: Equatable { case idle, loading, ready, failed, fallback }

    private(set) var url: URL?
    private(set) var format: SpreadsheetFormat?
    private(set) var state: State = .idle
    /// The sheet on screen.
    private(set) var source: SheetSource?
    /// A workbook's sheet names (one entry, the file's, for a CSV).
    private(set) var sheetNames: [String] = []
    private(set) var sheetIndex = 0
    /// False while a large CSV is still being indexed.
    private(set) var isComplete = true
    /// How many times a file has been read and shown (tests check that
    /// reading it doesn't make it reload).
    private(set) var presentations = 0
    /// The view's row order when sorted (display row → sheet row).
    private(set) var order: [Int]?
    private(set) var sortColumn: Int?
    private(set) var sortAscending = true
    /// The picked cell (display row, sheet column).
    private(set) var current: (row: Int, column: Int)?
    /// Called when the file loads, fails, or its status changes.
    var onChange: (() -> Void)?

    let tableView = SheetTableView()
    private let scrollView = NSScrollView()
    private let sheetTabs = NSSegmentedControl()
    private let sheetGlass = NSGlassEffectView()
    private let openGlass = NSGlassEffectView()
    private let openButton = NSButton(title: "", target: nil, action: nil)
    private let moreButton = NSButton()
    private lazy var openButtonWidth = openButton.widthAnchor.constraint(equalToConstant: 100)
    private let findBar = NSGlassEffectView()
    private let findField = NSSearchField()
    private let findCount = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let messageStack: NSStackView
    private(set) var fallback: DocumentPane?
    private var choices: [DocumentApp] = []
    private var workbook: XLSXReader.Workbook?
    private var sheets: [Int: CellSheet] = [:]
    private var encoding: DelimitedText.Encoding?
    private var watcher: FileWatcher?
    /// Stops the background read of the file being replaced.
    private var loadToken = LoadToken()
    private var version: DocumentFile.Version?
    private var generation = 0
    private var sortGeneration = 0
    private var findGeneration = 0
    private var spinnerDelay: DispatchWorkItem?
    private(set) var matches: [(row: Int, column: Int)] = []
    private var matchSet = Set<Int>()
    private(set) var matchIndex = -1
    /// A find is still going through the sheet.
    private(set) var isFinding = false

    static let rowHeight: CGFloat = 24
    /// Columns beyond this aren't shown (a sheet may have 16,384).
    static let columnLimit = 1000
    private static let rowNumberID = NSUserInterfaceItemIdentifier("row")

    override init(frame: NSRect) {
        messageStack = NSStackView(views: [icon, spinner, message])
        super.init(frame: frame)
        wantsLayer = true

        tableView.pane = self
        tableView.dataSource = self
        tableView.delegate = self
        tableView.headerView = SheetHeaderView()
        tableView.cornerView = SheetCornerView()
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        // Grid lines are the cells' and rows' own (only where there are rows).
        tableView.gridStyleMask = []
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        tableView.target = self
        tableView.doubleAction = #selector(showCell)
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        // The status line and page actions float over the foot.
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 44, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 44, right: 0)
        scrollView.isHidden = true

        sheetTabs.segmentStyle = .automatic
        sheetTabs.trackingMode = .selectOne
        sheetTabs.target = self
        sheetTabs.action = #selector(sheetChosen)
        let tabsRow = NSStackView(views: [sheetTabs])
        tabsRow.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        sheetGlass.contentView = tabsRow
        sheetGlass.cornerRadius = 16
        sheetGlass.isHidden = true

        // The open button matches the document viewer's.
        openButton.isBordered = false
        openButton.imagePosition = .imageLeading
        openButton.imageHugsTitle = true
        openButton.target = self; openButton.action = #selector(openPrimary)
        openButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        openButton.setContentHuggingPriority(.required, for: .horizontal)
        moreButton.isBordered = false
        moreButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More Ways to Open")
        moreButton.symbolConfiguration = .init(pointSize: 9.5, weight: .bold)
        moreButton.toolTip = "More Ways to Open"
        moreButton.target = self; moreButton.action = #selector(showMore)
        moreButton.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let divider = NSBox()
        divider.boxType = .separator
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true
        let row = NSStackView(views: [openButton, divider, moreButton])
        row.spacing = 7
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 9)
        openGlass.contentView = row
        openGlass.cornerRadius = 16
        openGlass.isHidden = true

        findField.placeholderString = "Find in Sheet"
        findField.delegate = self
        findField.sendsSearchStringImmediately = false
        findField.sendsWholeSearchString = false
        findField.target = self; findField.action = #selector(findChanged)
        findCount.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let previous = Self.findButton("chevron.up", "Previous Match (⇧↩)", #selector(findPrevious), target: self)
        let next = Self.findButton("chevron.down", "Next Match (↩)", #selector(findNext), target: self)
        let done = Self.findButton("xmark", "Done (Esc)", #selector(hideFind), target: self)
        let findRow = NSStackView(views: [findField, findCount, previous, next, done])
        findRow.spacing = 6
        findRow.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 6)
        findField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        findBar.contentView = findRow
        findBar.cornerRadius = 18
        findBar.isHidden = true

        icon.symbolConfiguration = .init(pointSize: 30, weight: .light)
        message.alignment = .center
        message.maximumNumberOfLines = 4
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        messageStack.orientation = .vertical
        messageStack.alignment = .centerX
        messageStack.spacing = 12
        messageStack.isHidden = true

        [scrollView, messageStack, sheetGlass, openGlass, findBar].forEach(addSubview)
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(columnResized), name: NSTableView.columnDidResizeNotification, object: tableView)
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func findButton(_ symbol: String, _ label: String, _ action: Selector, target: AnyObject) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: target, action: action)
        button.isBordered = false
        button.toolTip = label
        button.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    func applyTheme() {
        appearance = Theme.palette.appearance
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = Theme.secondary
        icon.contentTintColor = Theme.secondary
        findCount.textColor = Theme.secondary
        moreButton.contentTintColor = Theme.foreground
        updateOpenButton()
        SheetCellView.refreshStyle()
        tableView.headerView?.needsDisplay = true
        tableView.cornerView?.needsDisplay = true
        tableView.enumerateAvailableRowViews { rowView, _ in
            rowView.needsDisplay = true
            for index in 0..<rowView.numberOfColumns { (rowView.view(atColumn: index) as? NSView)?.needsDisplay = true }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: Layout

    /// The grid sits below the bar that holds the sheet tabs and the open button.
    private var gridFrame: NSRect {
        let top: CGFloat = openGlass.isHidden && sheetGlass.isHidden ? 0 : 52
        return NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - top))
    }

    override func layout() {
        super.layout()
        scrollView.frame = gridFrame
        fallback?.frame = bounds
        openGlass.contentView?.layoutSubtreeIfNeeded()
        let glass = openGlass.contentView?.fittingSize ?? openGlass.fittingSize
        openGlass.frame = NSRect(x: bounds.maxX - glass.width - 16, y: bounds.maxY - glass.height - 12, width: glass.width, height: glass.height)
        let tabs = sheetGlass.contentView?.fittingSize ?? .zero
        let tabsWidth = min(tabs.width, max(0, openGlass.frame.minX - 32))
        sheetGlass.frame = NSRect(x: 16, y: bounds.maxY - tabs.height - 12, width: tabsWidth, height: tabs.height)
        // Find sits in the bar, beside the open button.
        let find = findBar.fittingSize
        findBar.frame = NSRect(x: max(16, openGlass.frame.minX - find.width - 12), y: openGlass.frame.midY - find.height / 2,
                               width: find.width, height: find.height)
        let fitting = messageStack.fittingSize
        let width = min(max(fitting.width, 320), bounds.width - 40)
        messageStack.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - fitting.height) / 2).rounded(),
                                    width: width, height: fitting.height)
    }

    // MARK: Loading

    func show(_ url: URL) {
        suspend()
        self.url = url
        presentations = 0
        format = SpreadsheetFormat(url: url)
        state = .loading
        choices = DocumentApps.choices(for: url)
        updateOpenButton()
        openGlass.isHidden = false
        version = DocumentFile.Version(url)
        load(url, token: generation, keeping: false)
        watcher = FileWatcher(url: url) { [weak self] in self?.reload() }
    }

    /// Lets go of the file.
    func suspend() {
        generation += 1
        loadToken.cancel()
        sortGeneration += 1
        findGeneration += 1
        spinnerDelay?.cancel(); spinnerDelay = nil
        watcher = nil
        version = nil
        fallback?.suspend()
        fallback?.removeFromSuperview()
        fallback = nil
        workbook = nil
        sheets = [:]
        source = nil
        order = nil
        sortColumn = nil
        current = nil
        clearFind()
        findBar.isHidden = true
        sheetNames = []
        sheetIndex = 0
        encoding = nil
        isComplete = true
        tableView.sortDescriptors = []
        tableView.reloadData()
        scrollView.isHidden = true
        sheetGlass.isHidden = true
        openGlass.isHidden = true
        messageStack.isHidden = true
        spinner.stopAnimation(nil)
        url = nil
        format = nil
        state = .idle
    }

    /// The file changed on disk: show it again, only when it's really a new version.
    private func reload() {
        guard let url, state != .fallback else { return }
        let current = DocumentFile.Version(url)
        guard current != version else { return }
        version = current
        generation += 1
        loadToken.cancel()
        load(url, token: generation, keeping: true)
    }

    private func load(_ url: URL, token: Int, keeping: Bool) {
        let started = Date()
        if !keeping {
            let delay = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.state == .loading else { return }
                self.showProgress("Opening “\(url.lastPathComponent)”…")
            }
            spinnerDelay = delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: delay)
        }
        let format = SpreadsheetFormat(url: url) ?? .csv
        let cancel = LoadToken()
        loadToken = cancel
        let sheetToShow = keeping ? sheetIndex : 0
        let name = url.lastPathComponent
        let log = { (sheet: SheetSource) in
            AgentMediaLoader.log("spreadsheet \(name) \(sheet.rowCount)x\(sheet.columnCount) in \(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if format == .xlsx {
                let result = Result { () -> (XLSXReader.Workbook, CellSheet) in
                    let workbook = try XLSXReader.open(url)
                    let index = min(sheetToShow, workbook.sheets.count - 1)
                    return (workbook, try workbook.sheet(index))
                }
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    switch result {
                    case .success(let (workbook, sheet)):
                        self.workbook = workbook
                        self.sheets = [min(sheetToShow, workbook.sheets.count - 1): sheet]
                        self.sheetNames = workbook.sheets.map { $0.hidden ? "\($0.name) (hidden)" : $0.name }
                        self.sheetIndex = min(sheetToShow, workbook.sheets.count - 1)
                        self.present(sheet, complete: true, keeping: keeping)
                        log(sheet)
                    case .failure(let error):
                        self.showFallback(url, reason: (error as? XLSXReader.Failure)?.message ?? error.localizedDescription)
                    }
                }
                return
            }
            // Read, not mapped: the grid keeps these bytes, and a file
            // rewritten in place under a mapping would crash it.
            guard let data = try? Data(contentsOf: url) else {
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.fail(FileManager.default.fileExists(atPath: url.path) ? "Catalog doesn’t have permission to read it." : "The file is no longer there.")
                }
                return
            }
            guard data.count < DelimitedIndex.byteLimit else {
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.fail("It’s larger than 2 GB, more than Catalog’s grid reads.")
                }
                return
            }
            let text = DelimitedText.decode(data)
            let delimiter = DelimitedText.sniffDelimiter(text.bytes, format: format)
            // The first rows show at once; the rest arrive as they're indexed.
            let index = DelimitedIndex.build(text.bytes, delimiter: delimiter, checkpointRows: keeping ? 0 : 2000) { partial in
                let sheet = DelimitedSheet(name: name, index: partial, encoding: text.encoding, isComplete: false)
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.source == nil || !self.isComplete else { return }
                    self.encoding = text.encoding
                    self.present(sheet, complete: false, keeping: self.source != nil)
                }
                return !cancel.isCancelled
            }
            guard let index else { return }
            let sheet = DelimitedSheet(name: name, index: index, encoding: text.encoding)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.encoding = text.encoding
                self.sheetNames = [name]
                self.present(sheet, complete: true, keeping: keeping || self.source != nil)
                log(sheet)
            }
        }
    }

    /// Shows `sheet`, keeping the scroll position, sort and picked cell when
    /// it's the same file again (a reload, or more rows arriving).
    private func present(_ sheet: SheetSource, complete: Bool, keeping: Bool) {
        spinnerDelay?.cancel()
        spinner.stopAnimation(nil)
        messageStack.isHidden = true
        let previous = source
        let origin = scrollView.contentView.bounds.origin
        let sameColumns = keeping && previous?.columnCount == sheet.columnCount
        // The old sheet's order, matches and pick don't fit the new one: drop
        // them before the table asks for any cell of it.
        order = nil
        clearFind()
        if let current, current.row >= sheet.rowCount || current.column >= sheet.columnCount { self.current = nil }
        source = sheet
        isComplete = complete
        if complete { presentations += 1 }
        if !sameColumns { configureColumns(for: sheet, keepingWidths: keeping) }
        else { updateTitles(for: sheet) }
        tableView.reloadData()
        // The picked cell stays picked (its row selected) through a reload.
        if let current, !tableView.selectedRowIndexes.contains(current.row) {
            tableView.selectRowIndexes(IndexSet(integer: current.row), byExtendingSelection: false)
        }
        if keeping { tableView.scroll(origin) }
        // A sort waits for the whole file, then applies again.
        if complete, let column = sortColumn, column < sheet.columnCount { sort(column: column, ascending: sortAscending) }
        else if complete, sortColumn != nil || !tableView.sortDescriptors.isEmpty { sortColumn = nil; tableView.sortDescriptors = [] }
        updateSheetTabs()
        scrollView.isHidden = false
        state = .ready
        needsLayout = true
        onChange?()
        if complete { runScript() }
    }

    private func configureColumns(for sheet: SheetSource, keepingWidths: Bool) {
        let oldWidths = keepingWidths ? tableView.tableColumns.map(\.width) : []
        for column in tableView.tableColumns { tableView.removeTableColumn(column) }
        let font = SheetCellView.font
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let numbers = NSTableColumn(identifier: Self.rowNumberID)
        let lastLabel = sheet.rowCount > 0 ? sheet.rowLabel(sheet.rowCount - 1) : 1
        numbers.width = max(36, CGFloat(String(max(lastLabel, sheet.rowCount)).count) * digitWidth + 20)
        numbers.minWidth = 28
        numbers.resizingMask = []
        numbers.headerCell = SheetHeaderCell(textCell: "")
        tableView.addTableColumn(numbers)
        let sample = min(sheet.rowCount, 200)
        let averageCharacter = ("abcdefghijklmnopqrstuvwxyz ABCDEFGHIJ 0123456789" as NSString).size(withAttributes: [.font: font]).width / 48
        for column in 0..<min(sheet.columnCount, Self.columnLimit) {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(column)))
            let title = sheet.title(ofColumn: column)
            let header = SheetHeaderCell(textCell: title)
            header.column = column
            tableColumn.headerCell = header
            tableColumn.headerToolTip = "\(title) (column \(SpreadsheetFile.columnName(column)))"
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: String(column), ascending: true)
            tableColumn.minWidth = 36
            tableColumn.maxWidth = 2000
            if column + 1 < oldWidths.count {
                tableColumn.width = oldWidths[column + 1]
            } else if let preferred = sheet.preferredWidth(ofColumn: column) {
                tableColumn.width = min(max(CGFloat(preferred), 40), 480)
            } else {
                // From the title and the first rows' lengths, without measuring each.
                var longest = title.count + 2
                for row in 0..<sample { longest = max(longest, min(sheet.string(row: row, column: column).count, 60)) }
                tableColumn.width = min(max(CGFloat(longest) * averageCharacter + 20, 56), 320).rounded()
            }
            tableView.addTableColumn(tableColumn)
        }
    }

    private func updateTitles(for sheet: SheetSource) {
        for tableColumn in tableView.tableColumns {
            guard let header = tableColumn.headerCell as? SheetHeaderCell, let column = header.column else { continue }
            header.stringValue = sheet.title(ofColumn: column)
        }
        tableView.headerView?.needsDisplay = true
    }

    private func updateSheetTabs() {
        let showsTabs = workbook != nil && sheetNames.count > 0
        sheetGlass.isHidden = !showsTabs
        guard showsTabs else { return }
        if sheetTabs.segmentCount != sheetNames.count || (0..<sheetTabs.segmentCount).contains(where: { sheetTabs.label(forSegment: $0) != sheetNames[$0] }) {
            sheetTabs.segmentCount = sheetNames.count
            for (index, name) in sheetNames.enumerated() { sheetTabs.setLabel(name, forSegment: index) }
        }
        sheetTabs.selectedSegment = sheetIndex
        needsLayout = true
    }

    /// Shows another sheet of the workbook (read once, off the main thread).
    func selectSheet(_ index: Int) {
        guard let workbook, workbook.sheets.indices.contains(index), index != sheetIndex || source == nil else { return }
        sheetIndex = index
        sortColumn = nil
        tableView.sortDescriptors = []
        current = nil
        if let sheet = sheets[index] {
            present(sheet, complete: true, keeping: false)
            tableView.scroll(.zero)
            return
        }
        let token = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try workbook.sheet(index) }
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.sheetIndex == index else { return }
                switch result {
                case .success(let sheet):
                    self.sheets[index] = sheet
                    self.present(sheet, complete: true, keeping: false)
                    self.tableView.scroll(.zero)
                case .failure(let error):
                    self.fail((error as? XLSXReader.Failure)?.message ?? error.localizedDescription)
                }
            }
        }
    }

    @objc private func sheetChosen() { selectSheet(sheetTabs.selectedSegment) }

    /// A workbook the reader can't parse: Quick Look shows it instead.
    private func showFallback(_ url: URL, reason: String) {
        AgentMediaLoader.log("spreadsheet \(url.lastPathComponent) fallback: \(reason)")
        spinner.stopAnimation(nil)
        messageStack.isHidden = true
        scrollView.isHidden = true
        sheetGlass.isHidden = true
        openGlass.isHidden = true
        let pane = DocumentPane()
        pane.frame = bounds
        pane.onChange = { [weak self] in self?.onChange?() }
        addSubview(pane, positioned: .below, relativeTo: findBar)
        fallback = pane
        pane.show(url)
        state = .fallback
        onChange?()
    }

    private func fail(_ reason: String) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        scrollView.isHidden = true
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        icon.isHidden = false
        message.stringValue = "“\(url?.lastPathComponent ?? "")” can’t be shown. \(reason)"
        messageStack.isHidden = false
        state = .failed
        needsLayout = true
        onChange?()
    }

    private func showProgress(_ text: String) {
        icon.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        message.stringValue = text
        messageStack.isHidden = false
        needsLayout = true
    }

    // MARK: Cells

    /// The sheet row shown at display row `row` (sorted or not).
    func sheetRow(_ row: Int) -> Int { order.map { row < $0.count ? $0[row] : row } ?? row }

    func string(row: Int, column: Int) -> String {
        guard let source, row < source.rowCount, column < source.columnCount else { return "" }
        return source.string(row: sheetRow(row), column: column)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { source?.rowCount ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let source else { return nil }
        let cell = tableView.makeView(withIdentifier: SheetCellView.identifier, owner: nil) as? SheetCellView ?? SheetCellView()
        cell.identifier = SheetCellView.identifier
        if tableColumn.identifier == Self.rowNumberID {
            cell.configure(text: String(source.rowLabel(sheetRow(row))), style: .rowNumber)
            return cell
        }
        guard let column = Int(tableColumn.identifier.rawValue), column < source.columnCount else { return cell }
        let sheetRow = sheetRow(row)
        guard sheetRow < source.rowCount else { cell.configure(text: "", style: .text); return cell }
        let text = source.string(row: sheetRow, column: column)
        let numeric = !text.isEmpty && source.number(row: sheetRow, column: column) != nil
        let key = row << 16 | column
        cell.configure(text: text, style: numeric ? .number : .text,
                       match: matchSet.contains(key) ? (matchIndex >= 0 && matches[matchIndex].row == row && matches[matchIndex].column == column ? .current : .other) : nil,
                       picked: current.map { $0.row == row && $0.column == column } ?? false)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: SheetRowView.identifier, owner: nil) as? SheetRowView ?? SheetRowView()
        view.identifier = SheetRowView.identifier
        view.isOdd = row % 2 == 1
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }

    /// The picked cell follows the selection (↑/↓, or a click on a row).
    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        if row >= 0, tableView.selectedRowIndexes.count == 1, current?.row != row {
            pick(row: row, column: current?.column ?? 0, scroll: false)
        }
    }

    /// Picks a cell (display row, sheet column), selecting its row.
    func pick(row: Int, column: Int, scroll: Bool = true) {
        guard let source, row >= 0, row < source.rowCount, column >= 0, column < min(source.columnCount, Self.columnLimit) else { return }
        let previous = current
        current = (row, column)
        if !tableView.selectedRowIndexes.contains(row) { tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        redraw(previous)
        redraw(current)
        if scroll {
            tableView.scrollRowToVisible(row)
            tableView.scrollColumnToVisible(column + 1)
        }
    }

    private func redraw(_ cell: (row: Int, column: Int)?) {
        guard let cell, cell.row < tableView.numberOfRows else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integer: cell.row), columnIndexes: IndexSet(integer: cell.column + 1))
    }

    @objc private func columnResized() { tableView.headerView?.needsDisplay = true }

    // MARK: Sorting (the view only)

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key, let column = Int(key) else {
            // A sort still being worked out mustn't land after this.
            sortGeneration += 1
            sortColumn = nil
            order = nil
            tableView.reloadData()
            onChange?()
            return
        }
        sort(column: column, ascending: descriptor.ascending)
    }

    /// Sorts the view by a column, off the main thread: numbers by value
    /// before text, text in Finder's order, blanks last; ties keep the file's order.
    func sort(column: Int, ascending: Bool) {
        guard let source, column < source.columnCount else { return }
        sortColumn = column
        sortAscending = ascending
        let wanted = NSSortDescriptor(key: String(column), ascending: ascending)
        if tableView.sortDescriptors.first?.key != wanted.key || tableView.sortDescriptors.first?.ascending != ascending {
            tableView.sortDescriptors = [wanted]
            return
        }
        guard isComplete else { return }
        sortGeneration += 1
        let token = sortGeneration
        let pickedSheetRow = current.map { (sheetRow($0.row), $0.column) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let sorted = Self.sortedRows(source, column: column, ascending: ascending)
            DispatchQueue.main.async {
                guard let self, self.sortGeneration == token, self.source === source else { return }
                self.order = sorted
                self.clearFind()
                if let picked = pickedSheetRow, let row = sorted.firstIndex(of: picked.0) { self.current = (row, picked.1) }
                self.tableView.reloadData()
                if let current = self.current {
                    self.tableView.selectRowIndexes(IndexSet(integer: current.row), byExtendingSelection: false)
                    self.tableView.scrollRowToVisible(current.row)
                }
                self.onChange?()
            }
        }
    }

    static func sortedRows(_ source: SheetSource, column: Int, ascending: Bool) -> [Int] {
        let count = source.rowCount
        var numbers = [Double](repeating: .nan, count: count)
        var texts = [String](repeating: "", count: count)
        var kinds = [UInt8](repeating: 2, count: count) // 0 number, 1 text, 2 blank
        for row in 0..<count {
            let text = source.string(row: row, column: column)
            if text.isEmpty { continue }
            if let number = source.number(row: row, column: column) { numbers[row] = number; kinds[row] = 0 }
            else { texts[row] = text; kinds[row] = 1 }
        }
        return (0..<count).sorted { a, b in
            let ka = kinds[a], kb = kinds[b]
            if ka != kb {
                if ka == 2 || kb == 2 { return kb == 2 }
                return ascending ? ka < kb : ka > kb
            }
            switch ka {
            case 0:
                if numbers[a] != numbers[b] { return ascending ? numbers[a] < numbers[b] : numbers[a] > numbers[b] }
            case 1:
                let order = texts[a].localizedStandardCompare(texts[b])
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            default: break
            }
            return a < b
        }
    }

    /// Back to the file's order.
    @objc func clearSort() {
        tableView.sortDescriptors = []
    }

    // MARK: Copying

    /// ⌘C: the picked cell, or the selected rows as tab-separated text.
    func copySelection(to pasteboard: NSPasteboard = .general) {
        guard let source else { NSSound.beep(); return }
        let rows = tableView.selectedRowIndexes
        let text: String
        if rows.count > 1 {
            text = rows.map { row in
                (0..<source.columnCount).map { SheetText.cell(string(row: row, column: $0)) }.joined(separator: "\t")
            }.joined(separator: "\n")
        } else if let current {
            text = string(row: current.row, column: current.column)
        } else if let row = rows.first {
            text = (0..<source.columnCount).map { SheetText.cell(string(row: row, column: $0)) }.joined(separator: "\t")
        } else {
            NSSound.beep(); return
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc func copyCell(_ sender: Any?) {
        guard let current else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string(row: current.row, column: current.column), forType: .string)
    }

    @objc func copyRows(_ sender: Any?) {
        guard let source else { return }
        var rows = tableView.selectedRowIndexes
        if rows.isEmpty, let current { rows = IndexSet(integer: current.row) }
        let text = rows.map { row in (0..<source.columnCount).map { SheetText.cell(string(row: row, column: $0)) }.joined(separator: "\t") }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func copyColumn(_ sender: Any?) {
        guard let source, let column = current?.column else { return }
        let text = ([source.title(ofColumn: column)] + (0..<source.rowCount).map { string(row: $0, column: column) }).map(SheetText.cell).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The picked cell's whole text in a popover, to read and select.
    @objc func showCell() {
        if tableView.clickedRow >= 0, tableView.clickedColumn > 0 { pick(row: tableView.clickedRow, column: tableView.clickedColumn - 1, scroll: false) }
        guard let current, let source else { return }
        let text = string(row: current.row, column: current.column)
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
        field.string = text.isEmpty ? "" : text
        field.isEditable = false
        field.isSelectable = true
        field.drawsBackground = false
        field.font = Theme.interfaceFont(size: 13)
        field.textColor = Theme.foreground
        field.textContainerInset = NSSize(width: 10, height: 10)
        field.textContainer?.widthTracksTextView = true
        field.layoutManager?.ensureLayout(for: field.textContainer!)
        let used = field.layoutManager?.usedRect(for: field.textContainer!).height ?? 20
        let height = min(max(used + 20, 40), 360)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: height))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = used + 20 > 360
        scroll.documentView = field
        field.frame = NSRect(x: 0, y: 0, width: 320, height: max(height, used + 20))
        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        ThemeAppearance.follow(popover)
        let rect = tableView.frameOfCell(atColumn: current.column + 1, row: current.row)
        popover.show(relativeTo: rect, of: tableView, preferredEdge: .maxY)
        AgentMediaLoader.log("spreadsheet cell \(source.title(ofColumn: current.column)) shown")
    }

    /// The grid's right-click menu.
    func menu(forRow row: Int, column: Int) -> NSMenu {
        if row >= 0, column >= 0, !tableView.selectedRowIndexes.contains(row) || tableView.selectedRowIndexes.count == 1 { pick(row: row, column: column, scroll: false) }
        else if row >= 0, column >= 0 { current = (row, column) }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if current != nil { add("Copy Cell", #selector(copyCell(_:))) }
        let count = max(tableView.selectedRowIndexes.count, current == nil ? 0 : 1)
        if count > 0 { add(count > 1 ? "Copy \(count) Rows" : "Copy Row", #selector(copyRows(_:))) }
        if current != nil { add("Copy Column", #selector(copyColumn(_:))) }
        if current != nil { add("Show Cell", #selector(showCell)) }
        if sortColumn != nil { menu.addItem(.separator()); add("Original Order", #selector(clearSort)) }
        let opens = choices.filter { $0.kind != .finder }
        if !opens.isEmpty { menu.addItem(.separator()) }
        for choice in opens {
            let item = NSMenuItem(title: choice.title, action: #selector(openChoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.title
            menu.addItem(item)
        }
        if let url {
            let items = ImageClipboard.menuItems(for: url)
            if !items.isEmpty { menu.addItem(.separator()); items.forEach(menu.addItem) }
        }
        return menu
    }

    // MARK: Find

    func showFind() {
        guard source != nil else { NSSound.beep(); return }
        findBar.isHidden = false
        needsLayout = true
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc func hideFind() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        clearFind()
        tableView.reloadData()
        if window?.firstResponder === findField.currentEditor() { window?.makeFirstResponder(tableView) }
    }

    private func clearFind() {
        findGeneration += 1
        matches = []
        matchSet = []
        matchIndex = -1
        isFinding = false
        findCount.stringValue = ""
    }

    @objc private func findChanged() { find(findField.stringValue) }

    /// Finds `query` in every cell (ignoring case and accents), in the view's
    /// order, off the main thread; the first match is picked as soon as it's
    /// found and the rest arrive in batches.
    func find(_ query: String) {
        clearFind()
        if findField.stringValue != query { findField.stringValue = query }
        tableView.reloadData()
        guard let source, !query.isEmpty else { return }
        let token = findGeneration
        let order = self.order
        let columns = min(source.columnCount, Self.columnLimit)
        isFinding = true
        findCount.stringValue = "…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var batch: [(row: Int, column: Int)] = []
            var total = 0, sent = 0
            var cancelled = false
            func flush(_ done: Bool) {
                let found = batch
                sent += found.count
                batch = []
                let semaphore = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    defer { semaphore.signal() }
                    guard let self, self.findGeneration == token else { cancelled = true; return }
                    self.addMatches(found, done: done)
                }
                semaphore.wait()
            }
            // A CSV's rows are first checked in their bytes: most can be
            // skipped without decoding a cell.
            let delimited = source as? DelimitedSheet
            let needle: [UInt8]? = query.allSatisfy { $0.isASCII } && !query.contains("\"") ? Array(query.lowercased().utf8) : nil
            for row in 0..<source.rowCount {
                let sheetRow = order.map { $0[row] } ?? row
                let candidate = needle.flatMap { needle in delimited.map { $0.index.mightContain(row: sheetRow + 1, needle: needle) } } ?? true
                for column in 0..<columns where candidate && source.string(row: sheetRow, column: column).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    batch.append((row, column))
                    total += 1
                }
                // The first match at once (to pick it), then in batches.
                if batch.count >= 2000 || (sent == 0 && !batch.isEmpty) { flush(false) }
                if cancelled || total >= 100_000 { break }
            }
            if !cancelled { flush(true) }
        }
    }

    private func addMatches(_ found: [(row: Int, column: Int)], done: Bool) {
        let first = matches.isEmpty && !found.isEmpty
        matches += found
        for match in found { matchSet.insert(match.row << 16 | match.column) }
        if done { isFinding = false }
        if first { select(0) } else { updateFindCount() }
        if done, matches.isEmpty, !findField.stringValue.isEmpty { findCount.stringValue = "Not found" }
        // Matches on screen light up.
        let visible = Range(tableView.rows(in: tableView.visibleRect)) ?? 0..<0
        if !found.isEmpty || done {
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: visible), columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns))
        }
        AgentMediaLoader.log("spreadsheet find \(matches.count)\(done ? " done" : "")")
    }

    private func updateFindCount() {
        findCount.stringValue = matches.isEmpty ? (isFinding ? "…" : "") : "\(matchIndex + 1) of \(matches.count)\(isFinding ? "+" : "")"
        needsLayout = true
    }

    private func select(_ index: Int) {
        guard !matches.isEmpty else { NSSound.beep(); return }
        let previous = matchIndex >= 0 ? matches[matchIndex] : nil
        matchIndex = (index + matches.count) % matches.count
        let match = matches[matchIndex]
        redraw(previous)
        pick(row: match.row, column: match.column)
        updateFindCount()
    }

    @objc func findNext() { select(matchIndex + 1) }
    @objc func findPrevious() { select(matchIndex - 1) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if matches.isEmpty { findChanged() }
            else if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious() } else { findNext() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hideFind()
            return true
        default:
            return false
        }
    }

    // MARK: Opening elsewhere

    private func updateOpenButton() {
        guard let primary = choices.first else { return }
        let title = NSAttributedString(string: primary.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: Theme.foreground,
        ])
        openButton.attributedTitle = title
        openButton.image = DocumentApps.icon(for: primary)
        openButtonWidth.constant = ceil(title.size().width) + (openButton.image.map { ceil($0.size.width) + 6 } ?? 0) + 6
        openButtonWidth.isActive = true
        openButton.contentTintColor = Theme.foreground
        openButton.toolTip = primary.url.map { "Open “\(url?.lastPathComponent ?? "")” in \($0.deletingPathExtension().lastPathComponent)" }
        let more = choices.count > 1
        moreButton.isHidden = !more
        (openGlass.contentView as? NSStackView)?.views.forEach { if $0 is NSBox { $0.isHidden = !more } }
        (openGlass.contentView as? NSStackView)?.edgeInsets.right = more ? 9 : 13
        needsLayout = true
    }

    @objc func openPrimary() {
        guard let choice = choices.first, let url else { return }
        DocumentApps.open(url, with: choice)
    }

    @objc private func showMore() {
        let menu = NSMenu()
        for choice in choices.dropFirst() {
            let item = NSMenuItem(title: choice.title, action: #selector(openChoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.title
            item.image = DocumentApps.icon(for: choice)
            if choice.kind == .finder, menu.items.count > 0 { menu.addItem(.separator()) }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 6), in: moreButton)
    }

    @objc private func openChoice(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String, let choice = choices.first(where: { $0.title == title }), let url else { return }
        DocumentApps.open(url, with: choice)
    }

    // MARK: Status and the assistant

    var focusView: NSView { fallback?.focusView ?? tableView }

    #if CATALOG_TESTING
    var scrollViewForTests: NSScrollView { scrollView }
    #endif

    // MARK: Test-mode scripting

    /// Test mode, for snapshots: once the first spreadsheet has loaded,
    /// `--sheet-select N` shows the workbook's Nth sheet, `--sheet-sort
    /// "column[,desc]"` (a number or title) sorts, `--sheet-pick "row,column"`
    /// picks a cell (1-based), `--sheet-find "text"` finds.
    static let valueFlags: Set<String> = ["--sheet-select", "--sheet-sort", "--sheet-pick", "--sheet-find"]
    nonisolated(unsafe) private static var scripted = false

    private func runScript() {
        guard AppState.isTesting, !Self.scripted, source != nil else { return }
        Self.scripted = true
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        var delay = 0.0
        func later(_ work: @escaping () -> Void) {
            delay += 0.6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        if let sheet = value("--sheet-select").flatMap(Int.init) { later { self.selectSheet(sheet - 1) } }
        if let sort = value("--sheet-sort") {
            let parts = sort.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            later {
                guard let source = self.source, let name = parts.first else { return }
                let column = Int(name).map { $0 - 1 } ?? (0..<source.columnCount).first { source.title(ofColumn: $0).lowercased() == name.lowercased() }
                if let column { self.sort(column: column, ascending: parts.dropFirst().first?.lowercased() != "desc") }
            }
        }
        if let pick = value("--sheet-pick") {
            let parts = pick.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2 { later { self.pick(row: parts[0] - 1, column: parts[1] - 1) } }
        }
        if let query = value("--sheet-find") { later { self.findBar.isHidden = false; self.needsLayout = true; self.find(query) } }
    }

    /// The status line: name, kind, sheet, size of the grid, encoding, file size.
    func status(name: String) -> String {
        if let fallback { return fallback.status(name: name) }
        var parts = [name]
        if let format { parts.append(format.displayName) }
        if sheetNames.count > 1, sheetNames.indices.contains(sheetIndex) { parts.append(sheetNames[sheetIndex]) }
        if let source {
            let rows = source.rowCount.formatted()
            parts.append(isComplete ? "\(rows) row\(source.rowCount == 1 ? "" : "s") × \(source.columnCount)" : "Loading… \(rows) rows")
            if source.columnCount > Self.columnLimit { parts.append("first \(Self.columnLimit) columns shown") }
        }
        if let column = sortColumn, let source, column < source.columnCount { parts.append("sorted by \(source.title(ofColumn: column))\(sortAscending ? "" : " ↓")") }
        if let encoding, encoding != .utf8 { parts.append(encoding.rawValue) }
        if let url, let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    /// What the assistant is told about the open sheet: its shape, columns
    /// and first rows, and (for CSV/TSV) that the table tools edit it.
    var agentText: String? {
        if let fallback { return fallback.text }
        guard let source, let format else { return nil }
        var lines = ["\(format.displayName) — \(sheetNames.count > 1 ? "sheet “\(source.name)” of \(sheetNames.count) (\(sheetNames.joined(separator: ", "))), " : "")\(source.rowCount) rows × \(source.columnCount) columns."]
        lines.append(format.isDelimited
            ? "Edit it with the table tools (tables_list / tables_read / tables_edit with this file's path): it is one table whose first line is the header; never retype it."
            : "Read-only: tables_read reads its sheets (each sheet's first row is its header); there is no editing.")
        lines.append("First rows (tab-separated):")
        lines.append(SheetText.tsv(source, rows: 0..<min(source.rowCount, 30), limit: 12_000))
        if source.rowCount > 30 { lines.append("… \(source.rowCount - 30) more rows") }
        return lines.joined(separator: "\n")
    }
}

/// A flag a background read checks to stop early.
final class LoadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

// MARK: - The table view

/// The grid's table: ⌘C copies the picked cell or rows, ⌘F finds, ←/→ move
/// the picked cell, the right-click menu copies.
final class SheetTableView: NSTableView {
    weak var pane: SpreadsheetPane?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point), column = self.column(at: point)
        super.mouseDown(with: event)
        if row >= 0, column > 0, !event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command) {
            pane?.pick(row: row, column: column - 1, scroll: false)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let pane, let current = pane.current else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .leftArrow?: pane.pick(row: current.row, column: current.column - 1)
        case .rightArrow?: pane.pick(row: current.row, column: current.column + 1)
        case .carriageReturn?, .enter?: pane.showCell()
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { pane?.copySelection() }

    @objc func performFindPanelAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, item.tag != NSTextFinder.Action.showFindInterface.rawValue,
           item.tag != NSTextFinder.Action.setSearchString.rawValue { return }
        pane?.showFind()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return pane?.current != nil || !selectedRowIndexes.isEmpty
        case #selector(performFindPanelAction(_:)): return pane?.source != nil && item.tag == NSTextFinder.Action.showFindInterface.rawValue
        default: return super.validateUserInterfaceItem(item)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return pane?.menu(forRow: row(at: point), column: column(at: point) - 1)
    }
}

/// One cell, drawn directly (no text field): the table recycles a few
/// hundred of these however long the sheet is.
final class SheetCellView: NSView {
    enum Style { case text, number, rowNumber }
    enum Match { case current, other }
    static let identifier = NSUserInterfaceItemIdentifier("sheet-cell")

    private(set) var text = ""
    private var style = Style.text
    private var match: Match?
    private var picked = false

    nonisolated(unsafe) private static var attributes: [Style: [NSAttributedString.Key: Any]] = [:]
    nonisolated(unsafe) static var font = Theme.interfaceFont(size: 13)

    static func refreshStyle() {
        font = Theme.interfaceFont(size: 13)
        let paragraph = { (alignment: NSTextAlignment) -> NSParagraphStyle in
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            style.alignment = alignment
            return style
        }
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        attributes = [
            .text: [.font: font, .foregroundColor: Theme.foreground, .paragraphStyle: paragraph(.left)],
            .number: [.font: font, .foregroundColor: Theme.foreground, .paragraphStyle: paragraph(.right)],
            .rowNumber: [.font: digits, .foregroundColor: Theme.secondary, .paragraphStyle: paragraph(.right)],
        ]
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        if Self.attributes.isEmpty { Self.refreshStyle() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { true }

    nonisolated(unsafe) private static var lineHeights: [NSFont: CGFloat] = [:]
    /// A line of `font`'s height, as text lays out (cached).
    static func lineHeight(_ font: NSFont) -> CGFloat {
        if let height = lineHeights[font] { return height }
        let height = ceil(NSLayoutManager().defaultLineHeight(for: font))
        lineHeights[font] = height
        return height
    }
    override var wantsUpdateLayer: Bool { false }

    func configure(text: String, style: Style, match: Match? = nil, picked: Bool = false) {
        guard text != self.text || style != self.style || match != self.match || picked != self.picked else { return }
        self.text = text
        self.style = style
        self.match = match
        self.picked = picked
        toolTip = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if style == .rowNumber {
            Theme.tableHeaderFill.setFill()
            bounds.fill()
        }
        // The column's rule, on its right edge.
        Theme.tableRule.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        if let match {
            (match == .current ? NSColor.findHighlightColor : NSColor.findHighlightColor.withAlphaComponent(0.35)).setFill()
            bounds.insetBy(dx: 1, dy: 1).fill()
        }
        if picked {
            let ring = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 2
            (Theme.link ?? NSColor.controlAccentColor).setStroke()
            ring.stroke()
        }
        guard !text.isEmpty, let attributes = Self.attributes[style] else { return }
        // One line: line breaks inside a cell show as spaces.
        let line = text.contains(where: { $0 == "\n" || $0 == "\r" }) ? text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ") : text
        let font = attributes[.font] as? NSFont ?? Self.font
        let height = Self.lineHeight(font)
        // Room below the line for descenders; one line, truncated.
        let rect = NSRect(x: 7, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - 14), height: height + 3)
        var drawn = attributes
        if match == .current { drawn[.foregroundColor] = NSColor.black }
        (line as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: drawn)
    }
}

/// A row: faint stripes, and the theme's selection.
final class SheetRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("sheet-row")
    var isOdd = false { didSet { if oldValue != isOdd { needsDisplay = true } } }

    override func drawBackground(in dirtyRect: NSRect) {
        if isOdd {
            Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.035 : 0.03).setFill()
            dirtyRect.fill()
        }
        // The row's rule, along its foot.
        Theme.tableRule.setFill()
        NSRect(x: dirtyRect.minX, y: isFlipped ? bounds.maxY - 1 : 0, width: dirtyRect.width, height: 1).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selection.withAlphaComponent(0.55).setFill()
        bounds.fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// The header row, in the theme's colours.
final class SheetHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        Theme.background.withAlphaComponent(Theme.backgroundOpacity).setFill()
        dirtyRect.fill()
        Theme.tableHeaderFill.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
        Theme.tableHeaderRule.setFill()
        NSRect(x: dirtyRect.minX, y: bounds.maxY - 1, width: dirtyRect.width, height: 1).fill()
    }
}

/// A column's title, with its sort direction.
final class SheetHeaderCell: NSTableHeaderCell {
    /// The sheet column (nil for the row numbers).
    var column: Int?

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        Theme.background.withAlphaComponent(Theme.backgroundOpacity).setFill()
        cellFrame.fill()
        Theme.tableHeaderFill.setFill()
        cellFrame.fill()
        Theme.tableRule.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY, width: 1, height: cellFrame.height).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        var textFrame = cellFrame.insetBy(dx: 7, dy: 0)
        let tableView = (controlView as? NSTableHeaderView)?.tableView
        if let column, let descriptor = tableView?.sortDescriptors.first, descriptor.key == String(column),
           let arrow = NSImage(systemSymbolName: descriptor.ascending ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold)) {
            let size = arrow.size
            let rect = NSRect(x: cellFrame.maxX - size.width - 8, y: cellFrame.midY - size.height / 2, width: size.width, height: size.height)
            let tinted = NSImage(size: size, flipped: false) { bounds in
                arrow.draw(in: bounds)
                Theme.secondary.set()
                bounds.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
            textFrame.size.width -= size.width + 6
        }
        guard !stringValue.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let font = NSFontManager.shared.convert(Theme.interfaceFont(size: 12.5), toHaveTrait: .boldFontMask)
        let height = SheetCellView.lineHeight(font)
        textFrame.origin.y = (cellFrame.midY - height / 2).rounded()
        textFrame.size.height = height + 3
        (stringValue as NSString).draw(with: textFrame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                       attributes: [.font: font, .foregroundColor: Theme.foreground, .paragraphStyle: paragraph])
    }
}

/// The corner above the vertical scroller.
final class SheetCornerView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Theme.background.withAlphaComponent(Theme.backgroundOpacity).setFill()
        bounds.fill()
        Theme.tableHeaderFill.setFill()
        bounds.fill()
    }
}
