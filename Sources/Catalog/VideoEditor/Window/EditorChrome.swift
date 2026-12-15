import AppKit

/// The row along the window's top, level with the window buttons: the
/// project's name (and whether it's edited), its format, and toggles for
/// the inspector and the assistant.
final class EditorTopBar: NSView {
    static let height = PageMetrics.tabBarHeight
    var leadingInset: CGFloat = 80 { didSet { needsLayout = true } }
    var title = "" { didSet { titleLabel.stringValue = title; needsLayout = true } }
    var subtitle: String? { didSet { subtitleLabel.stringValue = subtitle.map { "— \($0)" } ?? ""; needsLayout = true } }
    var detail = "" { didSet { detailLabel.stringValue = detail; needsLayout = true } }
    var inspectorShown = true { didSet { applyTheme() } }
    var assistantShown = false { didSet { applyTheme() } }
    var onInspector: (() -> Void)?
    var onAssistant: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let inspectorButton = NSButton()
    private let assistantButton = NSButton()
    private let hairline = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        subtitleLabel.font = .systemFont(ofSize: 13)
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for label in [titleLabel, subtitleLabel, detailLabel] { label.lineBreakMode = .byTruncatingTail; addSubview(label) }
        configure(inspectorButton, "sidebar.right", "Inspector (⌥⌘I)", #selector(inspectorTapped))
        configure(assistantButton, "bubble.left", "Assistant (⌘J)", #selector(assistantTapped))
        hairline.wantsLayer = true
        addSubview(hairline)
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    // Dragging the bar moves the window, as a titlebar does.
    override var mouseDownCanMoveWindow: Bool { true }

    private func configure(_ button: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        button.toolTip = tip
        button.target = self
        button.action = action
        button.refusesFirstResponder = true
        addSubview(button)
    }

    @objc private func inspectorTapped() { onInspector?() }
    @objc private func assistantTapped() { onAssistant?() }

    func applyTheme() {
        titleLabel.textColor = Theme.foreground
        subtitleLabel.textColor = Theme.secondary
        detailLabel.textColor = Theme.secondary
        inspectorButton.contentTintColor = inspectorShown ? Theme.foreground : Theme.foreground.withAlphaComponent(0.5)
        assistantButton.contentTintColor = assistantShown ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.75)
        hairline.layer?.backgroundColor = Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.1 : 0.08).cgColor
    }

    override func layout() {
        super.layout()
        let center = TrafficLights.centerFromTop
        hairline.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        assistantButton.frame = NSRect(x: bounds.width - 40, y: center - 13, width: 28, height: 26)
        inspectorButton.frame = NSRect(x: assistantButton.frame.minX - 32, y: center - 13, width: 28, height: 26)
        titleLabel.sizeToFit(); subtitleLabel.sizeToFit(); detailLabel.sizeToFit()
        let gap: CGFloat = 6
        let available = inspectorButton.frame.minX - leadingInset - 24
        var titleWidth = min(titleLabel.frame.width, max(60, available - subtitleLabel.frame.width - detailLabel.frame.width - 3 * gap))
        titleWidth = max(0, titleWidth)
        let total = titleWidth + (subtitle == nil ? 0 : gap + subtitleLabel.frame.width) + gap * 2 + detailLabel.frame.width
        var x = max(leadingInset + 8, (bounds.width - total) / 2).rounded()
        let y = { (label: NSTextField) in (center - label.frame.height / 2).rounded() }
        titleLabel.frame = NSRect(x: x, y: y(titleLabel), width: titleWidth, height: titleLabel.frame.height)
        x += titleWidth + gap
        if subtitle != nil {
            subtitleLabel.frame.origin = NSPoint(x: x, y: y(subtitleLabel))
            x += subtitleLabel.frame.width + gap
        }
        subtitleLabel.isHidden = subtitle == nil
        detailLabel.frame.origin = NSPoint(x: x + gap, y: y(detailLabel) + 1)
        detailLabel.isHidden = detailLabel.frame.maxX > inspectorButton.frame.minX - 8
    }
}

/// The strip over the timeline: the tool (Selection, Blade), snapping,
/// undo and redo, timeline zoom, then Open in… (Resolve, Final Cut Pro),
/// Export and the assistant. Tool and
/// snapping are the session's (the timeline, menus and keys share them);
/// zoom acts on the timeline and its buttons follow its limits.
final class EditorToolbarStrip: NSView {
    static let height: CGFloat = 36
    let session: EditorSession
    var onExport: (() -> Void)?
    /// The "Open in…" button's menu (Resolve, Final Cut Pro, FCPXML, Reveal).
    var handoffMenu: (() -> NSMenu?)?
    var onAssistant: (() -> Void)?
    /// Sends an action down the responder chain (zoom, undo, redo).
    var onAction: ((Selector) -> Void)?
    var assistantShown = false { didSet { applyTheme() } }

    private let tools = NSSegmentedControl()
    private let snapButton = NSButton()
    private let undoButton = NSButton()
    private let redoButton = NSButton()
    private let zoomOut = NSButton()
    private let zoomIn = NSButton()
    private let zoomFit = NSButton()
    private let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    private let handoffButton = NSButton()
    private let assistantButton = NSButton()
    private let hairline = NSView()
    private var row: NSStackView!

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        tools.segmentCount = 2
        tools.trackingMode = .selectOne
        tools.setImage(NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Selection"), forSegment: 0)
        tools.setImage(NSImage(systemSymbolName: "scissors", accessibilityDescription: "Blade"), forSegment: 1)
        tools.setToolTip("Selection Tool (A)", forSegment: 0)
        tools.setToolTip("Blade Tool (B)", forSegment: 1)
        tools.setWidth(30, forSegment: 0)
        tools.setWidth(30, forSegment: 1)
        tools.controlSize = .small
        tools.segmentStyle = .separated
        tools.target = self
        tools.action = #selector(toolChanged)
        tools.refusesFirstResponder = true
        configure(snapButton, "arrow.right.and.line.vertical.and.arrow.left", "Snapping (N)", #selector(snapTapped))
        snapButton.setButtonType(.pushOnPushOff)
        configure(undoButton, "arrow.uturn.backward", "Undo (⌘Z)", #selector(undoTapped))
        configure(redoButton, "arrow.uturn.forward", "Redo (⇧⌘Z)", #selector(redoTapped))
        configure(zoomOut, "minus.magnifyingglass", "Zoom Out (⌘−)", #selector(zoomOutTapped))
        configure(zoomIn, "plus.magnifyingglass", "Zoom In (⌘=)", #selector(zoomInTapped))
        configure(zoomFit, "arrow.left.and.right.square", "Zoom to Fit (⇧Z)", #selector(zoomFitTapped))
        configure(assistantButton, "bubble.left", "Assistant (⌘J)", #selector(assistantTapped))
        configure(handoffButton, "arrow.up.forward.app", "Open in DaVinci Resolve or Final Cut Pro", #selector(handoffTapped))
        exportButton.bezelStyle = .push
        exportButton.controlSize = .small
        exportButton.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        exportButton.imagePosition = .imageLeading
        exportButton.target = self
        exportButton.action = #selector(exportTapped)
        exportButton.toolTip = "Export the timeline as a movie (⇧⌘E)"
        exportButton.refusesFirstResponder = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        row = NSStackView(views: [tools, divider(), snapButton, divider(), undoButton, redoButton, divider(), zoomOut, zoomIn, zoomFit,
                                  spacer, handoffButton, exportButton, assistantButton])
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        hairline.wantsLayer = true
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor), hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.topAnchor.constraint(equalTo: topAnchor), hairline.heightAnchor.constraint(equalToConstant: 1),
        ])
        applyTheme()
        observe()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private func divider() -> NSView {
        let view = NSBox()
        view.boxType = .separator
        view.widthAnchor.constraint(equalToConstant: 9).isActive = true
        view.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return view
    }

    private func configure(_ button: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        button.imageScaling = .scaleNone
        button.toolTip = tip
        button.target = self
        button.action = action
        button.refusesFirstResponder = true
        button.widthAnchor.constraint(equalToConstant: 26).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    func applyTheme() {
        appearance = NSAppearance(named: Theme.palette.isDark ? .darkAqua : .aqua)
        for button in [undoButton, redoButton, zoomOut, zoomIn, zoomFit, handoffButton] { button.contentTintColor = Theme.foreground.withAlphaComponent(0.85) }
        snapButton.contentTintColor = session.snapping ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.5)
        assistantButton.contentTintColor = assistantShown ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.75)
        hairline.layer?.backgroundColor = Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.1 : 0.08).cgColor
    }

    private func observe() {
        withObservationTracking {
            refresh()
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.observe() } }
        }
    }

    private func refresh() {
        tools.selectedSegment = session.tool == .blade ? 1 : 0
        snapButton.state = session.snapping ? .on : .off
        snapButton.contentTintColor = session.snapping ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.5)
        snapButton.toolTip = session.snapping ? "Snapping: On (N)" : "Snapping: Off (N)"
        let editable = !session.isReadOnly
        undoButton.isEnabled = session.canUndo && editable
        redoButton.isEnabled = session.canRedo && editable
        undoButton.toolTip = session.undoActionName.map { "Undo \($0) (⌘Z)" } ?? "Undo (⌘Z)"
        redoButton.toolTip = session.redoActionName.map { "Redo \($0) (⇧⌘Z)" } ?? "Redo (⇧⌘Z)"
        exportButton.isEnabled = session.project.duration > 0
        handoffButton.isEnabled = session.project.duration > 0
    }

    @objc private func toolChanged() { session.tool = tools.selectedSegment == 1 ? .blade : .selection }
    @objc private func snapTapped() { session.snapping = snapButton.state == .on }
    @objc private func undoTapped() { session.undo() }
    @objc private func redoTapped() { session.redo() }
    @objc private func zoomOutTapped() { onAction?(#selector(TimelineView.zoomTimelineOut(_:))) }
    @objc private func zoomInTapped() { onAction?(#selector(TimelineView.zoomTimelineIn(_:))) }
    @objc private func zoomFitTapped() { onAction?(#selector(TimelineView.zoomTimelineToFit(_:))) }

    /// The timeline's zoom limits, as it reports them.
    func setZoom(canZoomIn: Bool, canZoomOut: Bool) {
        zoomIn.isEnabled = canZoomIn
        zoomOut.isEnabled = canZoomOut
    }
    @objc private func exportTapped() { onExport?() }
    @objc private func handoffTapped() {
        guard let menu = handoffMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: handoffButton.bounds.height + 4), in: handoffButton)
    }
    @objc private func assistantTapped() { onAssistant?() }
}

/// A notice from the session (a read-only file, an outside change that
/// couldn't be used, a refused edit), shown over the top of the editor
/// until dismissed.
final class NoticeBanner: NSView {
    var message: String? {
        didSet {
            label.stringValue = message ?? ""
            isHidden = message == nil
            invalidateIntrinsicContentSize()
        }
    }
    var onDismiss: (() -> Void)?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let icon = NSImageView()
    private let close = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: 12)
        label.maximumNumberOfLines = 3
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")
        close.isBordered = false
        close.symbolConfiguration = .init(pointSize: 10, weight: .bold)
        close.target = self
        close.action = #selector(dismiss)
        close.refusesFirstResponder = true
        let stack = NSStackView(views: [icon, label, close])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
        isHidden = true
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        let dark = Theme.palette.isDark
        layer?.backgroundColor = (dark ? NSColor(white: 0.16, alpha: 0.96) : NSColor(white: 0.99, alpha: 0.97)).cgColor
        layer?.borderColor = Theme.wash.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 1
        label.textColor = Theme.foreground
        icon.contentTintColor = .systemOrange
        close.contentTintColor = Theme.secondary
    }

    @objc private func dismiss() { onDismiss?() }
}
