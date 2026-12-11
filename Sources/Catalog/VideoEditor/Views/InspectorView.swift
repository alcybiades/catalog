import AppKit
import Observation

/// Numeric and slider editing of the selection, compact like Resolve's
/// inspector: the project's settings when nothing is selected; transform,
/// crop, opacity, fades and volume for clips (shared values for several,
/// "—" where they differ); kind and length for a transition. Every field
/// scrubs by dragging and takes typed values; a drag is one undo step.
///
/// Sections flow into columns when the view is wide and short (under a
/// timeline, in the harness); in a narrow panel (the editor window's,
/// beside the viewer) they stack in one column that scrolls under the
/// fixed title.
final class InspectorView: NSView, ThemeRefreshing {
    let session: EditorSession
    private let scrollView = NSScrollView()
    private let content = InspectorContentView()

    private var subject: InspectorSubject = .project
    private var structure = ""
    private var sections: [InspectorSection] = []
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var fieldRows: [InspectorField: InspectorFieldRow] = [:]
    private var infoValues: [String: NSTextField] = [:]
    private var enabledBox: NSButton?
    private var resolutionPopup: NSPopUpButton?
    private var fpsPopup: NSPopUpButton?
    private var widthField: InspectorScrubField?
    private var heightField: InspectorScrubField?
    private var kindPopup: NSPopUpButton?
    private var durationField: InspectorScrubField?
    private var refreshScheduled = false
    var colors = TimelineColors.current

    static let headerHeight: CGFloat = 46
    static let rowHeight: CGFloat = 22
    static let columnWidth: CGFloat = 268

    init(session: EditorSession) {
        self.session = session
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 500))
        wantsLayer = true
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.font = NSFont.systemFont(ofSize: 10.5)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .allowed
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = content
        addSubview(scrollView)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Inspector")
        applyTheme()
        refresh()
        observe()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .themeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    // MARK: Observation

    private func observe() {
        withObservationTracking {
            _ = session.selection
            _ = session.project
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshScheduled = false
            refresh()
            observe()
        }
    }

    // MARK: Theme

    func applyTheme() {
        colors = TimelineColors.current
        appearance = Theme.palette.appearance
        layer?.backgroundColor = colors.header.cgColor
        titleLabel.textColor = colors.text
        subtitleLabel.textColor = colors.secondaryText
        structure = ""
        refresh()
    }

    @objc private func themeChanged() { applyTheme() }

    // MARK: Building

    /// Rebuilds the sections when what's shown changes kind; otherwise only updates values.
    func refresh() {
        let project = session.project
        subject = InspectorSubject(selection: session.selection, project: project)
        let newStructure: String
        switch subject {
        case .project:
            newStructure = "project"
        case .clips(let ids):
            let inspection = ClipInspection(project: project, ids: ids)
            newStructure = "clips|\(ids.count == 1)|\(inspection.fields.map(\.rawValue).joined(separator: ","))"
        case .transition:
            newStructure = "transition"
        }
        if newStructure != structure {
            structure = newStructure
            rebuild()
        }
        updateValues()
    }

    private func rebuild() {
        for section in sections { section.removeFromSuperview() }
        sections.removeAll()
        fieldRows.removeAll()
        infoValues.removeAll()
        enabledBox = nil
        resolutionPopup = nil
        fpsPopup = nil
        widthField = nil
        heightField = nil
        kindPopup = nil
        durationField = nil
        switch subject {
        case .project: buildProject()
        case .clips(let ids): buildClips(ClipInspection(project: session.project, ids: ids), single: ids.count == 1)
        case .transition: buildTransition()
        }
        for section in sections { content.addSubview(section) }
        needsLayout = true
    }

    private func section(_ title: String) -> InspectorSection {
        let section = InspectorSection(title: title, colors: colors)
        sections.append(section)
        return section
    }

    private func fieldRow(_ field: InspectorField, in section: InspectorSection, slider: ClosedRange<Double>? = nil) {
        let row = InspectorFieldRow(title: field.title, unit: field.unit, colors: colors, slider: slider)
        row.field.step = field.scrubStep(settings: session.project.settings)
        row.field.onBegin = { [weak self] in self?.session.beginUndoGroup(field.title) }
        row.field.onScrub = { [weak self] value in self?.setField(field, value) }
        row.field.onEnd = { [weak self] in self?.session.endUndoGroup() }
        row.field.onType = { [weak self] text in
            guard let value = field.parse(text) else { NSSound.beep(); return }
            self?.setField(field, value)
        }
        row.slider?.onBegin = { [weak self] in self?.session.beginUndoGroup(field.title) }
        row.slider?.onChange = { [weak self] value in self?.setField(field, value) }
        row.slider?.onEnd = { [weak self] in self?.session.endUndoGroup() }
        row.onReset = { [weak self] in self?.setField(field, field.defaultValue, actionName: "Reset \(field.title)") }
        section.add(row)
        fieldRows[field] = row
    }

    private func infoRow(_ title: String, key: String, in section: InspectorSection) {
        let row = InspectorInfoRow(title: title, colors: colors)
        section.add(row)
        infoValues[key] = row.value
    }

    private func buildProject() {
        let settings = section("Timeline")
        let resolution = NSPopUpButton(frame: .zero, pullsDown: false)
        resolution.controlSize = .small
        resolution.font = NSFont.systemFont(ofSize: 11)
        for preset in ProjectSettingsEdit.resolutions { resolution.addItem(withTitle: preset.name) }
        resolution.addItem(withTitle: "Custom")
        resolution.target = self
        resolution.action = #selector(resolutionChosen(_:))
        settings.add(InspectorControlRow(title: "Resolution", control: resolution, colors: colors))
        resolutionPopup = resolution
        for (title, isWidth) in [("Width", true), ("Height", false)] {
            let row = InspectorFieldRow(title: title, unit: "px", colors: colors, slider: nil, resettable: false)
            row.field.scrubbable = false
            row.field.onType = { [weak self] text in
                guard let self, let value = Int(text.filter(\.isNumber)), value >= 16, value <= 16384 else { NSSound.beep(); return }
                let even = value / 2 * 2
                self.applySettings(isWidth ? ProjectSettingsEdit.command(width: even, project: self.session.project)
                                           : ProjectSettingsEdit.command(height: even, project: self.session.project))
            }
            settings.add(row)
            if isWidth { widthField = row.field } else { heightField = row.field }
        }
        let fps = NSPopUpButton(frame: .zero, pullsDown: false)
        fps.controlSize = .small
        fps.font = NSFont.systemFont(ofSize: 11)
        for rate in FrameRate.standard { fps.addItem(withTitle: "\(ProjectSettingsEdit.fpsName(rate)) fps") }
        fps.target = self
        fps.action = #selector(fpsChosen(_:))
        settings.add(InspectorControlRow(title: "Frame Rate", control: fps, colors: colors))
        fpsPopup = fps
        let info = section("Project")
        infoRow("Duration", key: "duration", in: info)
        infoRow("Tracks", key: "tracks", in: info)
        infoRow("Clips", key: "clips", in: info)
        infoRow("Media", key: "media", in: info)
    }

    private func buildClips(_ inspection: ClipInspection, single: Bool) {
        let fields = Set(inspection.fields)
        if inspection.hasVideo {
            let transform = section("Transform")
            fieldRow(.positionX, in: transform)
            fieldRow(.positionY, in: transform)
            fieldRow(.scale, in: transform, slider: 0.1...4)
            fieldRow(.rotation, in: transform, slider: -180...180)
            let crop = section("Cropping")
            for field in [InspectorField.cropLeft, .cropTop, .cropRight, .cropBottom] { fieldRow(field, in: crop, slider: 0...100) }
            let composite = section("Composite")
            fieldRow(.opacity, in: composite, slider: 0...100)
        }
        if fields.contains(.volume) {
            let audio = section("Audio")
            fieldRow(.volume, in: audio, slider: -60...12)
        }
        let fades = section("Fades")
        fieldRow(.fadeIn, in: fades)
        fieldRow(.fadeOut, in: fades)
        let clip = section("Clip")
        let box = NSButton(checkboxWithTitle: "Enabled", target: self, action: #selector(enabledToggled(_:)))
        box.controlSize = .small
        box.font = NSFont.systemFont(ofSize: 11)
        box.allowsMixedState = true
        clip.add(InspectorControlRow(title: "", control: box, colors: colors))
        enabledBox = box
        if single {
            infoRow("Source", key: "source", in: clip)
            infoRow("Track", key: "track", in: clip)
            infoRow("Start", key: "start", in: clip)
            infoRow("End", key: "end", in: clip)
            infoRow("Duration", key: "duration", in: clip)
            infoRow("Source In", key: "sourceIn", in: clip)
        } else {
            infoRow("Clips", key: "count", in: clip)
            infoRow("Span", key: "span", in: clip)
        }
    }

    private func buildTransition() {
        let section = section("Transition")
        let kind = NSPopUpButton(frame: .zero, pullsDown: false)
        kind.controlSize = .small
        kind.font = NSFont.systemFont(ofSize: 11)
        kind.addItems(withTitles: ["Cross Dissolve", "Dip to Black"])
        kind.target = self
        kind.action = #selector(transitionKindChosen(_:))
        section.add(InspectorControlRow(title: "Kind", control: kind, colors: colors))
        kindPopup = kind
        let row = InspectorFieldRow(title: "Duration", unit: "fr", colors: colors, slider: nil, resettable: false)
        row.field.step = 0.25
        row.field.onBegin = { [weak self] in self?.session.beginUndoGroup("Transition Duration") }
        row.field.onScrub = { [weak self] value in self?.setTransitionDuration(Int(value.rounded())) }
        row.field.onEnd = { [weak self] in self?.session.endUndoGroup() }
        row.field.onType = { [weak self] text in
            guard let self, let frames = Timecode.parse(text, fps: self.session.project.settings.fps) else { NSSound.beep(); return }
            self.setTransitionDuration(frames)
        }
        section.add(row)
        durationField = row.field
        infoRow("Length", key: "length", in: section)
        infoRow("Longest", key: "max", in: section)
        infoRow("Cut", key: "cut", in: section)
    }

    // MARK: Values

    private func updateValues() {
        let project = session.project
        let settings = project.settings
        let fps = settings.fps
        switch subject {
        case .project:
            titleLabel.stringValue = "Project Settings"
            subtitleLabel.stringValue = session.fileURL?.lastPathComponent ?? "Untitled project"
            if let index = ProjectSettingsEdit.resolutions.firstIndex(where: { $0.width == settings.width && $0.height == settings.height }) {
                resolutionPopup?.selectItem(at: index)
            } else {
                resolutionPopup?.selectItem(at: ProjectSettingsEdit.resolutions.count)
            }
            widthField?.text = "\(settings.width)"
            widthField?.value = Double(settings.width)
            heightField?.text = "\(settings.height)"
            heightField?.value = Double(settings.height)
            fpsPopup?.selectItem(at: FrameRate.standard.firstIndex(of: fps) ?? 0)
            infoValues["duration"]?.stringValue = Timecode.string(project.duration, fps: fps)
            infoValues["tracks"]?.stringValue = "\(project.videoTracks.count) video, \(project.audioTracks.count) audio"
            infoValues["clips"]?.stringValue = "\(project.trackAddresses.reduce(0) { $0 + project[track: $1].clips.count })"
            infoValues["media"]?.stringValue = "\(project.media.count)"
        case .clips(let ids):
            let inspection = ClipInspection(project: project, ids: ids)
            if ids.count == 1, let clip = inspection.clips.first, let address = project.address(ofClip: clip.id) {
                let media = project.media(clip.mediaID)
                titleLabel.stringValue = media?.name ?? "Missing media"
                subtitleLabel.stringValue = "\(address.track.kind == .video ? "Video" : "Audio") clip on \(project[track: address.track].name)\(clip.linkID != nil ? " · linked" : "")\(session.offlineMedia[clip.mediaID] != nil ? " · offline" : "")"
                infoValues["source"]?.stringValue = media?.name ?? "—"
                infoValues["track"]?.stringValue = project[track: address.track].name
                infoValues["start"]?.stringValue = Timecode.string(clip.start, fps: fps)
                infoValues["end"]?.stringValue = Timecode.string(clip.end, fps: fps)
                infoValues["duration"]?.stringValue = Timecode.duration(clip.duration, fps: fps)
                infoValues["sourceIn"]?.stringValue = Timecode.string(fps.frame(atSeconds: clip.sourceIn.seconds), fps: fps)
            } else {
                titleLabel.stringValue = "\(inspection.clips.count) Clips"
                subtitleLabel.stringValue = "\(inspection.videoClips.count) video, \(inspection.audioClips.count) audio · shared values"
                infoValues["count"]?.stringValue = "\(inspection.clips.count)"
                if let first = inspection.clips.map(\.start).min(), let last = inspection.clips.map(\.end).max() {
                    infoValues["span"]?.stringValue = "\(Timecode.string(first, fps: fps)) – \(Timecode.string(last, fps: fps))"
                }
            }
            for (field, row) in fieldRows {
                let value = inspection.value(field, settings: settings)
                row.field.value = value ?? field.defaultValue
                row.field.isMixed = value == nil
                row.field.text = field.format(value)
                row.slider?.doubleValue = value ?? field.defaultValue
                let clips = inspection.clips(for: field)
                row.resetButton?.isEnabled = clips.contains { abs(field.value(of: $0, settings: settings) - field.defaultValue) > 1e-9 }
                if field == .fadeIn || field == .fadeOut {
                    row.field.step = max(0.25, 1 / max(1, fps.framesPerSecond / 30) * 0.25)
                }
            }
            switch inspection.enabled {
            case true?: enabledBox?.state = .on
            case false?: enabledBox?.state = .off
            case nil: enabledBox?.state = .mixed
            }
        case .transition(let id):
            guard let (_, transition) = project.transition(id) else { return }
            titleLabel.stringValue = transition.kind == .crossDissolve ? "Cross Dissolve" : "Dip to Black"
            let left = project.media(project.clip(transition.leftClip)?.mediaID ?? "")?.name ?? "?"
            let right = project.media(project.clip(transition.rightClip)?.mediaID ?? "")?.name ?? "?"
            subtitleLabel.stringValue = "\(left) → \(right)"
            kindPopup?.selectItem(at: transition.kind == .crossDissolve ? 0 : 1)
            durationField?.text = "\(transition.duration)"
            durationField?.value = Double(transition.duration)
            infoValues["length"]?.stringValue = Timecode.duration(transition.duration, fps: fps)
            let handles = project.cutHandles(left: transition.leftClip, right: transition.rightClip)
            infoValues["max"]?.stringValue = handles.map { "\($0.maxDuration(transition.kind)) frames" } ?? "—"
            infoValues["cut"]?.stringValue = project.clip(transition.rightClip).map { Timecode.string($0.start, fps: fps) } ?? "—"
        }
    }

    // MARK: Editing

    private func setField(_ field: InspectorField, _ value: Double, actionName: String? = nil) {
        guard case .clips(let ids) = subject else { return }
        let project = session.project
        let inspection = ClipInspection(project: project, ids: ids)
        guard let command = inspection.command(field, value: value, settings: project.settings) else { return }
        do { try session.apply(command, actionName: actionName ?? field.title) } catch {
            if let error = error as? EditError { session.notice = error.message }
        }
    }

    private func applySettings(_ command: EditCommand?) {
        guard let command else { return }
        do { try session.apply(command) } catch { NSSound.beep() }
        updateValues()
    }

    private func setTransitionDuration(_ frames: Int) {
        guard case .transition(let id) = subject,
              let duration = TimelineGestures.clampedTransitionDuration(project: session.project, transition: id, requested: frames),
              duration != session.project.transition(id)?.transition.duration else { return }
        try? session.apply(.setTransition(id: id, duration: duration), actionName: "Transition Duration")
    }

    @objc private func enabledToggled(_ sender: NSButton) {
        guard case .clips(let ids) = subject else { return }
        let enable = sender.state != .off
        let commands = ids.compactMap { id -> EditCommand? in
            guard let clip = session.project.clip(id), clip.enabled != enable else { return nil }
            return .setClip(id: id, properties: ClipProperties(enabled: enable))
        }
        guard !commands.isEmpty else { return }
        try? session.apply(commands.count == 1 ? commands[0] : .batch(commands: commands), actionName: enable ? "Enable Clip" : "Disable Clip")
    }

    @objc private func resolutionChosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard ProjectSettingsEdit.resolutions.indices.contains(index) else { return }
        let preset = ProjectSettingsEdit.resolutions[index]
        applySettings(ProjectSettingsEdit.command(width: preset.width, height: preset.height, project: session.project))
    }

    @objc private func fpsChosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard FrameRate.standard.indices.contains(index) else { return }
        let rate = FrameRate.standard[index]
        let project = session.project
        guard ProjectSettingsEdit.retimesClips(project, to: rate) else {
            applySettings(ProjectSettingsEdit.command(fps: rate, project: project))
            return
        }
        let alert = NSAlert()
        alert.messageText = "Change the frame rate to \(ProjectSettingsEdit.fpsName(rate)) fps?"
        alert.informativeText = "Every clip keeps its time in seconds, so clip positions and lengths are re-timed to the new rate and may move by a frame."
        alert.addButton(withTitle: "Change Frame Rate")
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.applySettings(ProjectSettingsEdit.command(fps: rate, project: self.session.project))
            } else {
                self.updateValues()
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    @objc private func transitionKindChosen(_ sender: NSPopUpButton) {
        guard case .transition(let id) = subject, let (_, transition) = session.project.transition(id) else { return }
        let kind: TransitionKind = sender.indexOfSelectedItem == 0 ? .crossDissolve : .dipToBlack
        guard kind != transition.kind, let handles = session.project.cutHandles(left: transition.leftClip, right: transition.rightClip) else { return }
        let duration = min(transition.duration, max(1, handles.maxDuration(kind)))
        do { try session.apply(.setTransition(id: id, kind: kind, duration: duration)) } catch { NSSound.beep(); updateValues() }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let width = bounds.width, height = bounds.height
        titleLabel.frame = NSRect(x: 12, y: 8, width: width - 24, height: 18)
        subtitleLabel.frame = NSRect(x: 12, y: 26, width: width - 24, height: 15)
        let available = max(0, height - Self.headerHeight)
        scrollView.frame = NSRect(x: 0, y: Self.headerHeight, width: width, height: available)
        // Sections flow into columns when the view is wider than tall (under a timeline).
        // Greedily: a section that doesn't fit below the last starts a new column.
        // One column (a narrow panel) scrolls instead.
        let maxColumns = max(1, Int(width / Self.columnWidth))
        var placement: [(column: Int, y: CGFloat)] = []
        var column = 0, y: CGFloat = 0
        for section in sections {
            if y + section.height > available, y > 0, column + 1 < maxColumns {
                column += 1
                y = 0
            }
            placement.append((column, y))
            y += section.height
        }
        let columns = (placement.map(\.column).max() ?? 0) + 1
        let contentHeight = zip(sections, placement).map { $1.y + $0.height }.max() ?? 0
        let columnWidth = columns == 1 ? width : min(width / CGFloat(columns), Self.columnWidth * 1.25)
        content.frame = NSRect(x: 0, y: 0, width: width, height: max(available, contentHeight + 8))
        for (section, place) in zip(sections, placement) {
            section.frame = NSRect(x: CGFloat(place.column) * columnWidth, y: place.y, width: columnWidth, height: section.height)
        }
    }
}

/// The scrolling page of sections.
final class InspectorContentView: NSView {
    override var isFlipped: Bool { true }
}

/// A titled group of rows.
final class InspectorSection: NSView {
    private let titleLabel: NSTextField
    private(set) var rows: [NSView] = []
    private let colors: TimelineColors

    init(title: String, colors: TimelineColors) {
        titleLabel = NSTextField(labelWithString: title.uppercased())
        self.colors = colors
        super.init(frame: .zero)
        titleLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        titleLabel.textColor = colors.secondaryText
        addSubview(titleLabel)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var height: CGFloat { 26 + CGFloat(rows.count) * InspectorView.rowHeight + 6 }

    func add(_ row: NSView) {
        rows.append(row)
        addSubview(row)
    }

    override func layout() {
        super.layout()
        titleLabel.frame = NSRect(x: 12, y: 9, width: bounds.width - 24, height: 14)
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 0, y: 26 + CGFloat(index) * InspectorView.rowHeight, width: bounds.width, height: InspectorView.rowHeight)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        colors.hairline.setFill()
        NSRect(x: 12, y: 0, width: bounds.width - 24, height: 1).fill()
    }
}

/// Label, scrub field, unit, optional slider and a reset button.
final class InspectorFieldRow: NSView {
    let label: NSTextField
    let field = InspectorScrubField()
    let unit: NSTextField
    let slider: InspectorSlider?
    let resetButton: InspectorIconButton?
    var onReset: (() -> Void)?

    init(title: String, unit unitText: String, colors: TimelineColors, slider range: ClosedRange<Double>?, resettable: Bool = true) {
        label = NSTextField(labelWithString: title)
        unit = NSTextField(labelWithString: unitText)
        if let range {
            let slider = InspectorSlider(frame: .zero)
            slider.minValue = range.lowerBound
            slider.maxValue = range.upperBound
            self.slider = slider
        } else {
            slider = nil
        }
        resetButton = resettable ? InspectorIconButton(symbol: "arrow.counterclockwise", tooltip: "Reset \(title)", target: nil, action: nil) : nil
        super.init(frame: .zero)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = colors.text.withAlphaComponent(0.85)
        label.lineBreakMode = .byTruncatingTail
        unit.font = NSFont.systemFont(ofSize: 9.5)
        unit.textColor = colors.secondaryText
        field.textColor = colors.text
        field.fill = colors.text.withAlphaComponent(colors.isDark ? 0.07 : 0.06)
        field.hoverFill = colors.text.withAlphaComponent(colors.isDark ? 0.12 : 0.1)
        field.setAccessibilityLabel(title)
        resetButton?.target = self
        resetButton?.action = #selector(reset)
        resetButton?.contentTintColor = colors.secondaryText
        for view in [label, field, unit] as [NSView] { addSubview(view) }
        if let slider { addSubview(slider) }
        if let resetButton { addSubview(resetButton) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    @objc private func reset() { onReset?() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        // Narrow (a side panel): tighter label and field columns, so the slider keeps room.
        let narrow = w < 300
        let labelWidth: CGFloat = narrow ? 58 : 68, fieldWidth: CGFloat = narrow ? 62 : 70
        label.frame = NSRect(x: 12, y: (h - 15) / 2, width: labelWidth, height: 15)
        field.frame = NSRect(x: 14 + labelWidth, y: 2, width: fieldWidth, height: h - 4)
        unit.frame = NSRect(x: field.frame.maxX + 3, y: (h - 13) / 2, width: 22, height: 13)
        let right = w - (resetButton == nil ? 10 : 28)
        if let slider {
            let x = unit.frame.maxX + 3
            slider.isHidden = right - x < 30
            slider.frame = NSRect(x: x, y: (h - 16) / 2, width: max(0, right - x), height: 16)
        }
        resetButton?.frame = NSRect(x: w - 24, y: (h - 16) / 2, width: 16, height: 16)
    }
}

/// A label and a read-only value.
final class InspectorInfoRow: NSView {
    let label: NSTextField
    let value = NSTextField(labelWithString: "—")

    init(title: String, colors: TimelineColors) {
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = colors.secondaryText
        value.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        value.textColor = colors.text
        value.lineBreakMode = .byTruncatingMiddle
        value.isSelectable = true
        addSubview(label)
        addSubview(value)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let h = bounds.height
        label.frame = NSRect(x: 12, y: (h - 15) / 2, width: 68, height: 15)
        value.frame = NSRect(x: 82, y: (h - 15) / 2, width: bounds.width - 92, height: 15)
    }
}

/// A label and a control (pop-up, checkbox).
final class InspectorControlRow: NSView {
    let label: NSTextField
    let control: NSControl

    init(title: String, control: NSControl, colors: TimelineColors) {
        label = NSTextField(labelWithString: title)
        self.control = control
        super.init(frame: .zero)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = colors.text.withAlphaComponent(0.85)
        addSubview(label)
        addSubview(control)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let h = bounds.height
        label.frame = NSRect(x: 12, y: (h - 15) / 2, width: 68, height: 15)
        let width = control is NSPopUpButton ? min(170, bounds.width - 92) : bounds.width - 92
        control.frame = NSRect(x: 80, y: (h - 20) / 2, width: width, height: 20)
    }
}
