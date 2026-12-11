import AppKit
import SwiftUI

/// A video editor window: one per project. The classic layout: the media
/// pool top-left, the viewer top-right with the inspector as a collapsible
/// column beside it, and the timeline across the bottom under a toolbar
/// strip, with draggable splits that are remembered. The assistant docks on
/// the right, as in editor windows. Same chrome as the main window: a
/// transparent titlebar with the native window buttons, the theme's
/// backdrop, every theme.
///
/// Menu commands arrive through the responder chain. Clip-level ones
/// (`splitClips:`, `rippleDelete:`, `addTransition:`, `linkClips:`,
/// `unlinkClips:`, `duplicate:`, `delete:`, `cut:`, `copy:`, `paste:`,
/// `selectAll:`) reach the timeline first when it has focus; this
/// controller handles them otherwise, from the session's selection and
/// playhead. `zoomTimelineIn:`, `zoomTimelineOut:` and `zoomTimelineToFit:`
/// are forwarded to the timeline view when it implements them.
final class VideoEditorWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate {
    let session: EditorSession
    let engine: PlaybackEngine
    /// The folder of the window the project was opened from (the assistant's fallback directory).
    let workspace: URL?
    /// Untitled projects keep a recovery copy under this id.
    let recoveryID: UUID
    /// A project from a recovery copy: closing it asks to save even if untouched since.
    private(set) var recovered = false

    let pool: MediaPoolView
    let viewer: ViewerView
    let timeline: TimelineView
    let inspector: InspectorView
    private let topBar = EditorTopBar()
    private let toolbar: EditorToolbarStrip
    private let notice = NoticeBanner()
    private let mainSplit = EditorSplitView()
    private let upperSplit = EditorSplitView()
    private let lowerArea = NSView()
    private let viewerSlot = NSView()
    private var container: NSView!
    private let body = NSView()
    private var trafficLights: TrafficLights!

    // The assistant, docked on the right.
    let agent = AgentSession()
    private let agentContainer = NSView()
    private var agentHost: PageHostingView<AgentPanel>!
    private let agentDivider = SidebarDivider()
    private var agentWidthConstraint: NSLayoutConstraint!
    private(set) var agentOpen = false
    private(set) var agentWidth: CGFloat = 330

    private var recoveryTimer: Timer?
    private var closing = false
    private var splitsRestored = false
    var onClose: ((VideoEditorWindowController) -> Void)?

    init(session: EditorSession, workspace: URL?, recoveryID: UUID = UUID(), recovered: Bool = false) {
        self.session = session
        self.workspace = workspace
        self.recoveryID = recoveryID
        self.recovered = recovered
        engine = PlaybackEngine(session: session)
        pool = MediaPoolView(session: session)
        viewer = ViewerView(session: session, engine: engine)
        timeline = TimelineView(session: session)
        inspector = InspectorView(session: session)
        toolbar = EditorToolbarStrip(session: session)
        let window = VideoEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                                       styleMask: [.titled, .fullSizeContentView, .closable, .miniaturizable, .resizable],
                                       backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 860, height: 560)
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        buildUI()
        trafficLights = TrafficLights(window: window)
        trafficLights.onChange = { [weak self] in self?.topBar.leadingInset = self?.trafficLights.leadingInset ?? 0 }
        topBar.leadingInset = trafficLights.leadingInset
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let size = NSSize(width: min(1440, visible.width - 80), height: min(900, visible.height - 60))
            window.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height), display: false)
        }
        observe()
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    var displayName: String {
        session.fileURL?.deletingPathExtension().lastPathComponent ?? "Untitled Project"
    }

    // MARK: UI

    private func buildUI() {
        guard let window else { return }
        container = applyTerminalBackdrop(to: window, windowButtons: true)
        for view in [topBar, body, notice, agentContainer, agentDivider] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        topBar.onInspector = { [weak self] in self?.toggleInspector(nil) }
        topBar.onAssistant = { [weak self] in self?.toggleAgent(nil) }

        mainSplit.isVertical = false
        mainSplit.delegate = self
        upperSplit.isVertical = true
        upperSplit.delegate = self
        upperSplit.arrangesAllSubviews = true
        viewerSlot.addSubview(viewer)
        viewer.translatesAutoresizingMaskIntoConstraints = false
        pin(viewer, to: viewerSlot)
        for view in [pool, viewerSlot, inspector] as [NSView] { upperSplit.addArrangedSubview(view) }
        upperSplit.setHoldingPriority(.init(260), forSubviewAt: 0)
        upperSplit.setHoldingPriority(.init(240), forSubviewAt: 1)
        upperSplit.setHoldingPriority(.init(270), forSubviewAt: 2)
        inspector.isHidden = AppState.defaults.object(forKey: Self.inspectorHiddenKey) as? Bool ?? false

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        timeline.translatesAutoresizingMaskIntoConstraints = false
        lowerArea.addSubview(toolbar)
        lowerArea.addSubview(timeline)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: lowerArea.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: lowerArea.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: lowerArea.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: EditorToolbarStrip.height),
            timeline.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            timeline.leadingAnchor.constraint(equalTo: lowerArea.leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: lowerArea.trailingAnchor),
            timeline.bottomAnchor.constraint(equalTo: lowerArea.bottomAnchor),
        ])
        mainSplit.addArrangedSubview(upperSplit)
        mainSplit.addArrangedSubview(lowerArea)
        mainSplit.setHoldingPriority(.init(240), forSubviewAt: 0)
        mainSplit.setHoldingPriority(.init(250), forSubviewAt: 1)
        mainSplit.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(mainSplit)
        pin(mainSplit, to: body)

        toolbar.onExport = { [weak self] in self?.exportVideo(nil) }
        toolbar.onAssistant = { [weak self] in self?.toggleAgent(nil) }
        toolbar.onAction = { [weak self] selector in self?.send(selector) }
        notice.onDismiss = { [weak self] in self?.session.notice = nil }
        viewer.onExitFullScreen = { [weak self] in self?.restoreViewer() }

        // The assistant.
        agentHost = PageHostingView(rootView: AgentPanel(session: agent, style: .docked, actions: AgentPanel.Actions(
            close: { [weak self] in self?.setAgentOpen(false) },
            toggleDocked: { [weak self] in self?.setAgentOpen(false) },
            dragChanged: {}, dragEnded: {})))
        agentHost.sizingOptions = []
        agentHost.translatesAutoresizingMaskIntoConstraints = false
        agentContainer.wantsLayer = true
        agentContainer.layer?.masksToBounds = true
        agentContainer.addSubview(agentHost)
        pin(agentHost, to: agentContainer)
        agentDivider.onResize = { [weak self] x in
            guard let self, let window = self.window else { return }
            self.agentWidth = max(280, min(window.frame.width - x, 720))
            self.updateAgentPanel()
            VideoEditorWindows.shared.sessionChanged()
        }
        configureAgent()
        agentWidthConstraint = agentContainer.widthAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: container.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: agentContainer.leadingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: EditorTopBar.height),
            body.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: agentContainer.leadingAnchor),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            notice.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            notice.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, constant: -40),
            agentContainer.topAnchor.constraint(equalTo: container.topAnchor),
            agentContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            agentContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            agentWidthConstraint,
            agentDivider.centerXAnchor.constraint(equalTo: agentContainer.leadingAnchor),
            agentDivider.widthAnchor.constraint(equalToConstant: 6),
            agentDivider.topAnchor.constraint(equalTo: container.topAnchor),
            agentDivider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(themeDidChange), name: .themeDidChange, object: nil)
        updateAgentPanel()
        applyTheme()
    }

    private func pin(_ view: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor), view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            view.topAnchor.constraint(equalTo: parent.topAnchor), view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    private func applyTheme() {
        topBar.applyTheme()
        toolbar.applyTheme()
        notice.applyTheme()
        mainSplit.needsDisplay = true
        upperSplit.needsDisplay = true
        let panel = Theme.palette.sidebarFill.cgColor
        pool.layer?.backgroundColor = panel
        lowerArea.wantsLayer = true
        lowerArea.layer?.backgroundColor = panel
    }

    @objc private func themeDidChange() {
        guard let window else { return }
        applyThemeBackdrop(to: window)
        applyTheme()
        window.contentView?.refreshTheme()
        viewer.refreshTheme()
    }

    // MARK: Splits

    private static let splitKey = "videoEditorSplits"
    private static let inspectorHiddenKey = "videoEditorInspectorHidden"

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        restoreSplits()
    }

    /// Puts the splits where they were last left (fractions of the window), else the default layout.
    func restoreSplits() {
        guard !splitsRestored, let window else { return }
        splitsRestored = true
        window.contentView?.layoutSubtreeIfNeeded()
        let saved = AppState.defaults.dictionary(forKey: Self.splitKey) as? [String: Double] ?? [:]
        let height = mainSplit.bounds.height, width = upperSplit.bounds.width
        mainSplit.setPosition(height * (saved["top"] ?? 0.56), ofDividerAt: 0)
        upperSplit.setPosition(max(200, width * (saved["pool"] ?? 0.24)), ofDividerAt: 0)
        if !inspector.isHidden {
            upperSplit.setPosition(width - max(240, width * (saved["inspector"] ?? 0.22)), ofDividerAt: 1)
        }
        mainSplit.needsDisplay = true
        upperSplit.needsDisplay = true
    }

    private func saveSplits() {
        guard splitsRestored, mainSplit.bounds.height > 0, upperSplit.bounds.width > 0 else { return }
        var saved = AppState.defaults.dictionary(forKey: Self.splitKey) as? [String: Double] ?? [:]
        saved["top"] = Double(upperSplit.frame.height / mainSplit.bounds.height)
        saved["pool"] = Double(pool.frame.width / upperSplit.bounds.width)
        if !inspector.isHidden { saved["inspector"] = Double(inspector.frame.width / upperSplit.bounds.width) }
        AppState.defaults.set(saved, forKey: Self.splitKey)
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        if splitView === mainSplit { return max(proposed, 220) }
        return index == 0 ? max(proposed, 180) : max(proposed, pool.frame.maxX + 360)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        if splitView === mainSplit { return min(proposed, splitView.bounds.height - 150) }
        if index == 0 { return min(proposed, splitView.bounds.width - (inspector.isHidden ? 0 : inspector.frame.width) - 360) }
        return min(proposed, splitView.bounds.width - 220)
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // The panes are translucent: the split view's own dividers must redraw where they now are.
        (notification.object as? NSView)?.needsDisplay = true
        if NSEvent.pressedMouseButtons & 1 != 0 { saveSplits() }
    }

    @objc func toggleInspector(_ sender: Any?) {
        let width = upperSplit.bounds.width
        let saved = AppState.defaults.dictionary(forKey: Self.splitKey) as? [String: Double] ?? [:]
        let poolWidth = pool.frame.width
        inspector.isHidden.toggle()
        AppState.defaults.set(inspector.isHidden, forKey: Self.inspectorHiddenKey)
        upperSplit.adjustSubviews()
        // The viewer takes (or gives) the inspector's room; the pool keeps its width.
        upperSplit.setPosition(poolWidth, ofDividerAt: 0)
        if !inspector.isHidden {
            upperSplit.setPosition(width - max(240, width * (saved["inspector"] ?? 0.22)), ofDividerAt: 1)
        }
        upperSplit.needsDisplay = true
        topBar.inspectorShown = !inspector.isHidden
    }

    // MARK: Session

    private func observe() {
        withObservationTracking {
            _ = session.project
            _ = session.hasUnsavedChanges
            _ = session.fileURL
            _ = session.notice
            _ = session.isReadOnly
            _ = session.selection
            _ = session.playhead
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.closing else { return }
                    self.sessionChanged()
                    self.observe()
                }
            }
        }
    }

    private var lastProject: Project?

    private func sessionChanged() {
        updateTitle()
        notice.message = session.notice
        if session.project != lastProject {
            lastProject = session.project
            scheduleRecovery()
        }
        updateAgentContext()
    }

    func updateTitle() {
        guard let window else { return }
        let edited = session.fileURL == nil ? isUntitledEdited : session.hasUnsavedChanges
        window.title = displayName
        window.representedURL = session.fileURL
        window.isDocumentEdited = edited
        topBar.title = displayName
        topBar.subtitle = (session.isReadOnly ? "Read-Only" : edited ? "Edited" : nil)
        let settings = session.project.settings
        topBar.detail = "\(settings.width)×\(settings.height) · \(settings.fps.den == 1 ? "\(settings.fps.num)" : String(format: "%.3f", settings.fps.framesPerSecond)) fps"
        topBar.inspectorShown = !inspector.isHidden
        topBar.assistantShown = agentOpen
    }

    /// An untitled project the user has changed (or one recovered from a crash).
    var isUntitledEdited: Bool { session.fileURL == nil && (session.canUndo || recovered) }

    // MARK: Recovery copies

    private func scheduleRecovery() {
        guard session.fileURL == nil else { return }
        recoveryTimer?.invalidate()
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeRecovery() }
        }
    }

    /// Mirrors an untitled, edited project into the recovery folder.
    func writeRecovery() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        guard session.fileURL == nil else { VideoRecoveryStore.remove(id: recoveryID); return }
        guard isUntitledEdited else { return }
        VideoRecoveryStore.write(session.project, id: recoveryID, title: displayName)
    }

    // MARK: Assistant

    private func configureAgent() {
        // The assistant's live editing tools act on this window (see EditorAgentHub).
        EditorAgentHub.shared.register(session, timeline: timeline, workspace: workspace)
        agent.contextProvider = { [weak self] in
            guard let self else { return AgentContext(kind: .other, title: "", workingDirectory: AgentSession.defaultDirectory) }
            return EditorAssistantContext.context(for: self.session, title: self.displayName, workspace: self.workspace)
        }
        agent.openFile = { url in VideoEditorWindows.shared.openElsewhere(url) }
        agent.prepareToSend = { [weak self] in
            // The assistant reads the file: write what the user sees.
            guard let self, self.session.fileURL != nil, self.session.hasUnsavedChanges else { return }
            try? self.session.save()
        }
        updateAgentContext()
    }

    private func updateAgentContext() {
        let label = session.fileURL?.lastPathComponent ?? displayName
        if agent.contextLabel != label { agent.contextLabel = label }
        if agent.contextKind != .videoProject { agent.contextKind = .videoProject }
        let directory = EditorAssistantContext.workingDirectory(for: session, workspace: workspace)
        if agent.workingDirectory != directory { agent.workingDirectory = directory }
        if agent.workspaceRoot != workspace { agent.workspaceRoot = workspace }
    }

    @objc func toggleAgent(_ sender: Any?) { setAgentOpen(!agentOpen) }

    func setAgentOpen(_ open: Bool, width: CGFloat? = nil) {
        if let width { agentWidth = max(280, min(width, 720)) }
        guard open != agentOpen || width != nil else { return }
        agentOpen = open
        agent.activeStyle = open ? .docked : nil
        updateAgentPanel()
        if open {
            SidebarTransition.fadeIn([agentHost])
            window?.makeFirstResponder(agentHost)
            AgentAccounts.shared.refresh()
            agent.requestFocus()
        } else {
            window?.makeFirstResponder(viewer)
        }
        topBar.assistantShown = open
        toolbar.assistantShown = open
        VideoEditorWindows.shared.sessionChanged()
    }

    private func updateAgentPanel() {
        let available = window?.contentView?.bounds.width ?? 1200
        agentWidthConstraint.constant = agentOpen ? min(agentWidth, max(260, available - 860)) : 0
        agentContainer.isHidden = !agentOpen
        agentDivider.isHidden = !agentOpen
    }

    // MARK: Window

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isUntitledEdited, !session.project.media.isEmpty || session.project.duration > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes to “\(displayName)”?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save…")
        alert.addButton(withTitle: "Cancel")
        let dontSave = alert.addButton(withTitle: "Don't Save")
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = [.command]
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.promptForSave { saved in if saved { self.window?.close() } }
            case .alertThirdButtonReturn:
                VideoRecoveryStore.remove(id: self.recoveryID)
                self.recovered = false
                self.discardOnClose = true
                self.window?.close()
            default: break
            }
        }
        return false
    }

    private var discardOnClose = false

    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        if viewer.fullScreen != nil { viewer.toggleFullScreen() }
        recoveryTimer?.invalidate()
        if session.fileURL != nil || discardOnClose { VideoRecoveryStore.remove(id: recoveryID) }
        exportSheet?.cancel()
        engine.tearDown()
        pool.tearDown()
        session.close()
        agent.store.detach(agent)
        NotificationCenter.default.removeObserver(self)
        onClose?(self)
    }

    func windowDidResize(_ notification: Notification) {
        updateAgentPanel()
        VideoEditorWindows.shared.sessionChanged()
    }

    func windowDidMove(_ notification: Notification) { VideoEditorWindows.shared.sessionChanged() }

    /// Quitting: titled projects write any pending autosave, untitled ones a recovery copy.
    func prepareForQuit() {
        if session.fileURL != nil, session.hasUnsavedChanges { try? session.save() }
        writeRecovery()
    }

    private func restoreViewer() {
        viewer.translatesAutoresizingMaskIntoConstraints = false
        viewerSlot.addSubview(viewer)
        pin(viewer, to: viewerSlot)
        window?.makeFirstResponder(viewer)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        if !TransportKeys.handle(event, session: session, engine: engine, fullScreen: { [weak self] in self?.viewer.toggleFullScreen() }) {
            super.keyDown(with: event)
        }
    }

    /// Sends an action down the responder chain from the window's first responder.
    func send(_ selector: Selector) {
        NSApp.sendAction(selector, to: nil, from: self)
    }

    // MARK: Documents

    @objc func saveDocument(_ sender: Any?) {
        guard session.fileURL != nil else { promptForSave(); return }
        do { try session.save() } catch { showError(error) }
        recovered = false
        updateTitle()
    }

    @objc func saveDocumentAs(_ sender: Any?) { promptForSave() }

    func promptForSave(completion: ((Bool) -> Void)? = nil) {
        guard let window else { completion?(false); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [VideoEditorWindows.projectType]
        panel.nameFieldStringValue = displayName + "." + ProjectFile.fileExtension
        panel.directoryURL = session.fileURL?.deletingLastPathComponent() ?? workspace ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        panel.message = "Media is referenced by path; media in the project's folder is saved relative to it."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { completion?(false); return }
            completion?(self.save(to: url))
        }
    }

    @discardableResult
    func save(to url: URL) -> Bool {
        do {
            try session.save(to: url)
        } catch {
            showError(error)
            return false
        }
        VideoRecoveryStore.remove(id: recoveryID)
        recovered = false
        (NSApp.delegate as? AppDelegate)?.addRecentFile(url)
        updateTitle()
        updateAgentContext()
        VideoEditorWindows.shared.sessionChanged()
        return true
    }

    private func showError(_ error: Error) {
        guard let window else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }

    /// Back to the file as last saved on disk, as one undoable step.
    @objc func revertDocumentToSaved(_ sender: Any?) {
        guard let url = session.fileURL else { return }
        do {
            let contents = try ProjectFile.read(url)
            try session.revert(to: contents.project)
        } catch {
            showError(error)
        }
    }

    @objc func openDocument(_ sender: Any?) {
        VideoEditorWindows.shared.showOpenPanel(from: window, workspace: workspace)
    }

    @objc func closeTab(_ sender: Any?) { window?.performClose(sender) }

    @objc func importMedia(_ sender: Any?) { pool.importMedia(sender) }

    @objc func toggleViewerFullScreen(_ sender: Any?) { viewer.toggleFullScreen() }

    // MARK: Export

    private(set) var exportSheet: ExportSheetController?

    @objc func exportVideo(_ sender: Any?) {
        showExportSheet(autostartTo: nil)
    }

    func showExportSheet(autostartTo destination: URL?) {
        guard exportSheet == nil, let window else { return }
        guard session.project.duration > 0 else { NSSound.beep(); return }
        engine.pause()
        let sheet = ExportSheetController(session: session, name: displayName,
                                          folder: session.fileURL?.deletingLastPathComponent() ?? workspace)
        sheet.onClose = { [weak self] in
            guard let self, let sheet = self.exportSheet else { return }
            window.endSheet(sheet.window!)
            self.exportSheet = nil
        }
        exportSheet = sheet
        window.beginSheet(sheet.window!)
        if let destination { sheet.model.destination = destination; sheet.model.start() }
    }

    // MARK: Edit menu

    @objc func undo(_ sender: Any?) { if session.canUndo { session.undo() } else { NSSound.beep() } }
    @objc func redo(_ sender: Any?) { if session.canRedo { session.redo() } else { NSSound.beep() } }

    @objc func cut(_ sender: Any?) { run { try self.session.cutSelection() } }
    @objc func copy(_ sender: Any?) { if !session.copySelection() { NSSound.beep() } }
    @objc func paste(_ sender: Any?) { run { if try self.session.paste() == nil { NSSound.beep() } } }
    @objc func delete(_ sender: Any?) { deleteSelection(ripple: false) }
    @objc func rippleDelete(_ sender: Any?) { deleteSelection(ripple: true) }

    @objc override func selectAll(_ sender: Any?) {
        let project = session.project
        session.selection.clips = Set(project.trackAddresses.flatMap { project[track: $0].clips.map(\.id) })
    }

    @objc func duplicate(_ sender: Any?) {
        guard !session.selection.clips.isEmpty else { NSSound.beep(); return }
        run { try self.session.apply(.duplicateClips(ids: Array(self.session.selection.clips))) }
    }

    private func deleteSelection(ripple: Bool) {
        guard !session.selection.clips.isEmpty else { NSSound.beep(); return }
        run { try self.session.apply(.deleteClips(ids: Array(self.session.selection.clips), ripple: ripple)) }
    }

    // MARK: Timeline menu (fallbacks when the timeline doesn't have focus)

    @objc func splitClips(_ sender: Any?) {
        let ids = session.selection.clips.isEmpty ? nil : Array(session.selection.clips)
        run { try self.session.apply(.splitClips(atFrame: self.session.playhead, ids: ids)) }
    }

    @objc func addTransition(_ sender: Any?) {
        // The cut nearest the playhead on a track holding a selected clip (else any track).
        let project = session.project
        let playhead = session.playhead
        var best: (track: Track, left: Clip, right: Clip, distance: Int)?
        for address in project.trackAddresses {
            let track = project[track: address]
            guard !track.locked else { continue }
            let relevant = session.selection.clips.isEmpty || track.clips.contains { session.selection.clips.contains($0.id) }
            guard relevant else { continue }
            for (left, right) in zip(track.clips, track.clips.dropFirst()) where left.end == right.start {
                if !session.selection.clips.isEmpty, !session.selection.clips.contains(left.id), !session.selection.clips.contains(right.id) { continue }
                let distance = abs(right.start - playhead)
                if best == nil || distance < best!.distance { best = (track, left, right, distance) }
            }
        }
        guard let best else { session.notice = "No cut to add a transition to: place the playhead near a cut between two adjacent clips."; return }
        let duration = Timecode.nominal(project.settings.fps)
        run { try self.session.apply(.addTransition(track: best.track.id, leftClip: best.left.id, rightClip: best.right.id, duration: duration)) }
    }

    @objc func linkClips(_ sender: Any?) {
        guard session.selection.clips.count >= 2 else { NSSound.beep(); return }
        run { try self.session.apply(.link(ids: Array(self.session.selection.clips))) }
    }

    @objc func unlinkClips(_ sender: Any?) {
        guard !session.selection.clips.isEmpty else { NSSound.beep(); return }
        run { try self.session.apply(.unlink(ids: Array(self.session.selection.clips))) }
    }

    @objc func toggleSnapping(_ sender: Any?) { session.snapping.toggle() }

    @objc func selectTool(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        session.tool = item.tag == 1 ? .blade : .selection
    }

    @objc func zoomTimelineIn(_ sender: Any?) { forwardToTimeline(#selector(zoomTimelineIn(_:)), sender) }
    @objc func zoomTimelineOut(_ sender: Any?) { forwardToTimeline(#selector(zoomTimelineOut(_:)), sender) }
    @objc func zoomTimelineToFit(_ sender: Any?) { forwardToTimeline(#selector(zoomTimelineToFit(_:)), sender) }

    /// The timeline's zoom is its own: hand it the action if it takes it.
    private func forwardToTimeline(_ selector: Selector, _ sender: Any?) {
        if timeline.responds(to: selector) { timeline.perform(selector, with: sender) } else { NSSound.beep() }
    }

    private func run(_ edit: @escaping () throws -> Void) {
        do { try edit() } catch {
            session.notice = (error as? EditError)?.message ?? error.localizedDescription
        }
    }
}

extension VideoEditorWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let hasClips = !session.selection.clips.isEmpty
        let editable = !session.isReadOnly
        switch item.action {
        case #selector(undo(_:)):
            item.title = session.undoActionName.map { "Undo \($0)" } ?? "Undo"
            return session.canUndo && editable
        case #selector(redo(_:)):
            item.title = session.redoActionName.map { "Redo \($0)" } ?? "Redo"
            return session.canRedo && editable
        case #selector(cut(_:)), #selector(delete(_:)), #selector(rippleDelete(_:)), #selector(duplicate(_:)), #selector(unlinkClips(_:)):
            return hasClips && editable
        case #selector(copy(_:)):
            return hasClips
        case #selector(paste(_:)):
            return editable && NSPasteboard.general.data(forType: EditorSession.clipboardType) != nil
        case #selector(linkClips(_:)):
            return session.selection.clips.count >= 2 && editable
        case #selector(splitClips(_:)), #selector(addTransition(_:)):
            return editable && session.project.duration > 0
        case #selector(toggleSnapping(_:)):
            item.state = session.snapping ? .on : .off
            return true
        case #selector(selectTool(_:)):
            item.state = (item.tag == 1) == (session.tool == .blade) ? .on : .off
            return true
        case #selector(revertDocumentToSaved(_:)):
            return session.fileURL != nil && editable
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)):
            return editable
        case #selector(exportVideo(_:)):
            return exportSheet == nil && session.project.duration > 0
        case #selector(toggleAgent(_:)):
            item.title = agentOpen ? "Hide Assistant" : "Show Assistant"
            return true
        case #selector(toggleInspector(_:)):
            item.title = inspector.isHidden ? "Show Inspector" : "Hide Inspector"
            return true
        case #selector(zoomTimelineIn(_:)), #selector(zoomTimelineOut(_:)), #selector(zoomTimelineToFit(_:)):
            return timeline.responds(to: item.action!)
        default:
            return true
        }
    }
}

/// The editor's window. Some editor shortcuts are taken by other menus in
/// the note editor (⌘B is Bold, ⌘T New Note, ⌘L Search Wikipedia, ⌘= and
/// ⌘− the text size); here they go to the editor's commands first, unless a
/// text field is being edited.
final class VideoEditorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    static let shortcuts: [(key: String, modifiers: NSEvent.ModifierFlags, action: Selector)] = [
        ("b", [.command], #selector(VideoEditorWindowController.splitClips(_:))),
        ("t", [.command], #selector(VideoEditorWindowController.addTransition(_:))),
        ("l", [.command], #selector(VideoEditorWindowController.linkClips(_:))),
        ("l", [.command, .shift], #selector(VideoEditorWindowController.unlinkClips(_:))),
        ("=", [.command], #selector(VideoEditorWindowController.zoomTimelineIn(_:))),
        ("+", [.command], #selector(VideoEditorWindowController.zoomTimelineIn(_:))),
        ("-", [.command], #selector(VideoEditorWindowController.zoomTimelineOut(_:))),
        ("e", [.command, .shift], #selector(VideoEditorWindowController.exportVideo(_:))),
        ("i", [.command, .option], #selector(VideoEditorWindowController.toggleInspector(_:))),
    ]

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !(firstResponder is NSText) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if let shortcut = Self.shortcuts.first(where: { $0.key == key && $0.modifiers == modifiers }) {
                return NSApp.sendAction(shortcut.action, to: nil, from: self)
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // NSWindow answers undo: and redo: from its own undo manager; the editor's live in its session.
    @objc func undo(_ sender: Any?) { (windowController as? VideoEditorWindowController)?.undo(sender) }
    @objc func redo(_ sender: Any?) { (windowController as? VideoEditorWindowController)?.redo(sender) }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) || item.action == #selector(redo(_:)),
           let menuItem = item as? NSMenuItem, let controller = windowController as? VideoEditorWindowController {
            return controller.validateMenuItem(menuItem)
        }
        return super.validateUserInterfaceItem(item)
    }
}

/// A split view with hairline dividers in the theme's colors.
final class EditorSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.12 : 0.1) }
    override var mouseDownCanMoveWindow: Bool { false }
}
