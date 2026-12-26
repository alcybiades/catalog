import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    var openRecentMenu: NSMenu!
    private(set) var controllers: [EditorWindowController] = []
    private var settings: SettingsWindowController?

    /// The controller of the key window, else the frontmost one.
    var keyController: EditorWindowController? {
        if let key = NSApp.keyWindow, let c = controllers.first(where: { $0.window === key }) {
            return c
        }
        return controllers.first
    }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppState.migrateFromWrite()
        // Workspaces load (and migrate from the saved session) before any window.
        WorkspaceScripting.prepare(Array(CommandLine.arguments.dropFirst()))
        // Capture before any window exists: refreshChrome() overwrites the
        // stored session as windows come up.
        let savedWindows = AppState.defaults.array(forKey: "sessionWindows") as? [[String: Any]] ?? []
        // Scripting: `--assistant-model codex:<model>` (or claude-code:opus, claude-api, apple).
        if let index = CommandLine.arguments.firstIndex(of: "--assistant-model"), CommandLine.arguments.indices.contains(index + 1),
           let backend = AgentBackend(storageValue: CommandLine.arguments[index + 1]) {
            // Through the store: files passed at launch open (creating the
            // store) before this runs, so setting the preference alone is too late.
            AgentStore.shared.choose(backend)
        }
        // System and System Glass follow the app's effective appearance;
        // `--appearance light|dark` (test mode) overrides it in this instance only.
        ThemeStore.shared.followSystemAppearance(of: NSApp)
        AppearanceScripting.prepare(CommandLine.arguments)
        // Scripting: `--theme system|system-glass|plasma|dark|dark-glass|light|light-glass|paper`.
        if let index = CommandLine.arguments.firstIndex(of: "--theme"), CommandLine.arguments.indices.contains(index + 1),
           let choice = ThemeChoice(storageValue: CommandLine.arguments[index + 1]) {
            ThemeChoice.current = choice
        }
        // Scripting (before files open): `--video-time seconds` opens videos
        // and audio paused at that time; `--video-editor-stub` (test mode)
        // registers a stand-in editor so Open in Editor shows.
        if let index = CommandLine.arguments.firstIndex(of: "--video-time"), CommandLine.arguments.indices.contains(index + 1),
           let seconds = Double(CommandLine.arguments[index + 1]) {
            VideoPane.scriptedTime = seconds
        }
        // `--document-apps word,pages,default|none` (test mode) stands in
        // for the installed apps behind a document's Open in… button.
        DocumentApps.configureForTesting()
        // `--handoff-apps resolve,fcp|none` (test mode): the editor's Open in Resolve / Final Cut Pro only log.
        ProHandoff.configureForTesting()
        VideoEditorWindows.shared.register()
        if AppState.isTesting, CommandLine.arguments.contains("--video-editor-stub") {
            VideoEditorLauncher.handler = { url, _ in AgentMediaLoader.log("video editor stub opened \(url.lastPathComponent)") }
        }
        buildMainMenu()
        // `--timeline-harness file` / `--timeline-fixture N`: the timeline and inspector alone (see AGENTS.md).
        if TimelineHarness.launchIfRequested() { return }

        let args = Array(CommandLine.arguments.dropFirst())
        var cliFiles: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if Self.valueFlags.contains(arg) { skipNext = true; continue }
            if arg.hasPrefix("-") { continue }
            cliFiles.append(arg)
        }

        if args.contains("--video-editor") {
            // Scripting: the video editor alone (see EditorScripting).
            if !cliFiles.isEmpty {
                let controller = makeWindow()
                for path in cliFiles { controller.open(url: URL(fileURLWithPath: path)) }
            }
            EditorScripting.run(args)
        } else if !cliFiles.isEmpty {
            let controller = makeWindow()
            for path in cliFiles { controller.open(url: URL(fileURLWithPath: path)) }
        } else {
            restoreSession(savedWindows)
            restoreRecoveredDrafts()
            VideoEditorWindows.shared.restore()
            if controllers.isEmpty && VideoEditorWindows.shared.controllers.isEmpty { makeWindow() }
        }

        // Test runs open behind whatever the user is working in, never taking focus.
        if !AppState.isTesting { NSApp.activate(ignoringOtherApps: true) }

        // Debug: select line N fully and bold it, to reproduce artifacts.
        if let flagIndex = args.firstIndex(of: "--boldline"), args.indices.contains(flagIndex + 1),
           let lineNumber = Int(args[flagIndex + 1]), let tv = keyController?.textView {
            let ns = tv.string as NSString
            var lineStart = 0
            for _ in 0..<lineNumber {
                lineStart = NSMaxRange(ns.lineRange(for: NSRange(location: lineStart, length: 0)))
            }
            tv.setSelectedRange(ns.lineRange(for: NSRange(location: lineStart, length: 0)))
            tv.toggleBoldMD(nil)
        }

        // `--mcp-servers file.json` (test mode) lists fixture MCP servers in Settings.
        if let path = args.firstIndex(of: "--mcp-servers").flatMap({ args.indices.contains($0 + 1) ? args[$0 + 1] : nil }) {
            MCPStore.shared.loadFixture(URL(fileURLWithPath: path))
        }
        // Catalog Cloud: resumes syncing where it was turned on; otherwise does nothing.
        CloudStore.shared.start()
        CloudScripting.run(args)
        if args.contains("--settings") { openSettings(nil) }
        // Scripting: `--wiki "Title"` opens an article, `--assistant` shows
        // the assistant, and `--ask "Question"` sends it a question.
        func value(after flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
            return args[index + 1]
        }
        if let title = value(after: "--wiki") { keyController?.openArticle(title) }
        // `--view-lead` opens the article's lead image in the viewer once it
        // loads (`--view-caption "Text"` replaces its caption); `--view-zoom N`
        // opens viewers zoomed to N.
        if let zoom = value(after: "--view-zoom").flatMap(Double.init) { ImageViewer.scriptedZoom = CGFloat(zoom) }
        if args.contains("--view-lead") { viewLeadImage(caption: value(after: "--view-caption"), attempts: 40) }
        // `--wiki-search "Query"` opens the article bar's search field with
        // the query typed (and its suggestions) once the article loads.
        if let query = value(after: "--wiki-search") { openWikiSearch(query, attempts: 40) }
        // `--browse /folder` opens the icon browser there.
        if let path = value(after: "--browse") { keyController?.browse(URL(fileURLWithPath: path)) }
        // `--agents-dump path` writes the workspace's agents as JSON once
        // loaded, and again whenever they change; `--agent-sheet
        // new|info|picker` (test mode) shows that view for the `--browse` folder.
        let agentWorkspace = value(after: "--browse").map { URL(fileURLWithPath: $0) } ?? keyController?.workspace?.root
        if let path = value(after: "--agents-dump"), let agentWorkspace {
            dumpAgents(AgentRoster.roster(for: agentWorkspace), to: URL(fileURLWithPath: path))
        }
        if AppState.isTesting, let kind = value(after: "--agent-sheet"), let agentWorkspace {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
                showAgentSheet(kind, roster: AgentRoster.roster(for: agentWorkspace))
            }
        }
        // `--move-tab` runs Move Tab to New Window on the current tab.
        if args.contains("--move-tab"), let source = keyController { moveTab(from: source, at: source.current) }
        // `--swipe x,y,dx,dy` (test mode): four seconds in (after `--scroll`), a trackpad
        // gesture with momentum at window point x,y (from its top-left),
        // sent through the window's own event dispatch. With
        // `CATALOG_SCROLL_LOG=path`, each step logs where the page sits.
        if AppState.isTesting, let parts = value(after: "--swipe")?.split(separator: ",").compactMap({ Double($0) }),
           parts.count == 4, let window = keyController?.window {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                Self.swipe(in: window, at: NSPoint(x: parts[0], y: window.frame.height - parts[1]),
                           dx: Int32(parts[2]), dy: Int32(parts[3]))
            }
        }
        // `--resize-sweep from,to,steps` (test mode): five seconds in, resizes the
        // window's width from `from` to `to` and back in `steps` steps each way,
        // laying out and drawing each at once, and writes each step's time and
        // the p50/p95/max to `CATALOG_RESIZE_LOG` (default $TMPDIR/catalog-resize.log).
        if AppState.isTesting, let parts = value(after: "--resize-sweep")?.split(separator: ",").compactMap({ Double($0) }),
           parts.count == 3, let window = keyController?.window {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                Self.resizeSweep(window, from: parts[0], to: parts[1], steps: max(1, Int(parts[2])))
            }
        }
        // Showcase staging: `--frame x,y,w,h` in points from the primary
        // screen's top-left, `--media` for the open folder's icon browser,
        // `--transcript file.json` for a canned conversation (test mode only),
        // and `--assistant-docked` for the docked rather than floating panel.
        if let parts = value(after: "--frame")?.split(separator: ",").compactMap({ Double($0) }), parts.count == 4,
           let window = keyController?.window, let screen = NSScreen.screens.first {
            window.setFrame(NSRect(x: parts[0], y: screen.frame.maxY - parts[1] - parts[3], width: parts[2], height: parts[3]), display: true)
        }
        if args.contains("--media"), let controller = keyController, let root = controller.workspace?.root {
            controller.browse(root)
        }
        // `--transcript` may repeat, or name a folder of transcripts: one chat
        // each. Agents they name come from the `--browse` (or open) folder.
        let transcripts = args.indices.dropLast().filter { args[$0] == "--transcript" }.map { URL(fileURLWithPath: args[$0 + 1]) }
        if !transcripts.isEmpty { AgentStore.shared.loadTranscripts(transcripts, workspace: agentWorkspace) }
        // `--lightbox N` (test mode) opens the transcript's Nth media item (from 1) large.
        if AppState.isTesting, let number = value(after: "--lightbox").flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                let media = AgentStore.shared.current.items.flatMap(\.media)
                guard media.indices.contains(number - 1) else { return }
                AgentLightbox.show(media, at: media[number - 1], over: keyController?.window)
            }
        }
        if args.contains("--assistant") || args.contains("--assistant-docked") || value(after: "--ask") != nil || value(after: "--transcript") != nil {
            controllers.forEach { $0.setAgentOpen(true, docked: args.contains("--assistant-docked")) }
        }
        // `--chat-list` (test mode) opens the assistant's chat list.
        if AppState.isTesting, args.contains("--chat-list") {
            if !controllers.contains(where: \.agentOpen) { controllers.forEach { $0.setAgentOpen(true) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in keyController?.agent.requestChatList() }
        }
        if let offset = value(after: "--scroll").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in keyController?.scrollPage(to: CGFloat(offset)) }
        }
        // `--caret N` puts the note's caret at character N (live preview
        // reveals the syntax there, e.g. inside an embedded quote).
        if let caret = value(after: "--caret").flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                guard let textView = keyController?.textView else { return }
                textView.setSelectedRange(NSRange(location: min(max(0, caret), (textView.string as NSString).length), length: 0))
            }
        }
        if let question = value(after: "--ask") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in keyController?.agent.send(question) }
        }
        // Test mode: `--send "Text"` (repeatable) sends each message once the
        // chat has gone quiet; `--draft "Text"` types into the input;
        // `--agent-picker` opens the avatar button's picker.
        if AppState.isTesting {
            let sends = args.indices.dropLast().filter { args[$0] == "--send" }.map { args[$0 + 1] }
            if !sends.isEmpty {
                if !controllers.contains(where: \.agentOpen) { controllers.forEach { $0.setAgentOpen(true) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in sendWhenQuiet(sends[...]) }
            }
            if let draft = value(after: "--draft") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in keyController?.agent.draft = draft }
            }
            if args.contains("--agent-picker") {
                if !controllers.contains(where: \.agentOpen) { controllers.forEach { $0.setAgentOpen(true) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in keyController?.agent.requestAgentPicker() }
            }
        }
        // `--notes-mcp-info <file>` (test mode): the table tools' endpoint, for scripts.
        NoteToolScripting.run(args: args) { [weak self] in self?.keyController }
        QuietChatScripting.run(args: args) { [weak self] in self?.keyController?.agent }
        // The inbound MCP server for connected agents (off unless turned on in Settings).
        InboundMCPServer.launch(args: args)
        // `--permission-mcp-info <file>` (test mode): a permission endpoint, for scripts.
        AgentPermissionScripting.start(args: args) { [weak self] in self?.keyController }
        WorkspaceScripting.run(args, key: { [weak self] in self?.keyController }, all: { [weak self] in self?.controllers ?? [] })
        SidebarScripting.run(args) { [weak self] in self?.keyController }
        SidebarDropScripting.run(args) { [weak self] in self?.keyController }
        TypingScripting.run(args) { [weak self] in self?.keyController }
        AppearanceScripting.run(args) { [weak self] in
            args.contains("--settings") ? self?.settings?.window : self?.keyController?.window
        }
        if let outPath = value(after: "--snapshot") {
            let delay = Double(value(after: "--snapshot-delay") ?? "") ?? 0.8
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
                let targetWindow = args.contains("--settings") ? settings?.window
                    : args.contains("--video-editor") ? VideoEditorWindows.shared.snapshotWindow : keyController?.window
                guard let window = targetWindow else { return }
                // The window server's composite, so Liquid Glass and the
                // background blur appear as on screen (an app may always
                // capture its own windows).
                if let image = Self.windowImage(window) {
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: outPath))
                } else if let view = window.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: outPath))
                }
                keyController?.dumpLineFragments(to: outPath + ".layout.txt")
                // A sheet on it: path-sheet.png.
                if let sheet = window.attachedSheet, let image = Self.windowImage(sheet) {
                    let path = (outPath as NSString).deletingPathExtension + "-sheet.png"
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path))
                }
                // Windows over it (the assistant's media lightbox): path-child1.png, …
                for (offset, child) in (window.childWindows ?? []).enumerated() {
                    guard let image = Self.windowImage(child) else { continue }
                    let path = (outPath as NSString).deletingPathExtension + "-child\(offset + 1).png"
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path))
                }
                // `--snapshot-frames N` keeps capturing (`--snapshot-interval`
                // seconds apart, 0.1 by default) as path-f1.png, …, to catch animations.
                if let frames = value(after: "--snapshot-frames").flatMap(Int.init), frames > 0 {
                    let interval = Double(value(after: "--snapshot-interval") ?? "") ?? 0.1
                    for frame in 1...frames {
                        DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(frame)) {
                            guard let image = Self.windowImage(window) else { return }
                            let path = (outPath as NSString).deletingPathExtension + "-f\(frame).png"
                            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: path))
                        }
                    }
                }
                // Other editor windows (e.g. after --move-tab) beside it: name-2.png, …
                let others = controllers.compactMap(\.window).filter { $0 !== window && !args.contains("--settings") }
                for (offset, other) in others.enumerated() {
                    guard let image = Self.windowImage(other) else { continue }
                    let path = (outPath as NSString).deletingPathExtension + "-\(offset + 2).png"
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path))
                }
            }
        }
    }

    /// Scripting: sends the first message once no thread in the chat is
    /// working, then the rest the same way.
    private func sendWhenQuiet(_ messages: ArraySlice<String>) {
        guard let message = messages.first, let agent = keyController?.agent else { return }
        guard !agent.isResponding else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in sendWhenQuiet(messages) }
            return
        }
        agent.send(message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in sendWhenQuiet(messages.dropFirst()) }
    }

    /// Scripting: the roster as JSON, rewritten on every change.
    private func dumpAgents(_ roster: AgentRoster, to url: URL) {
        let agents = withObservationTracking {
            roster.agents
        } onChange: {
            DispatchQueue.main.async { [weak self] in self?.dumpAgents(roster, to: url) }
        }
        let entries: [[String: Any]] = agents.map { agent in
            ["id": agent.id.uuidString, "name": agent.name, "tagline": agent.tagline, "instructions": agent.instructions,
             "avatar": agent.avatarURL?.path ?? NSNull(), "directory": agent.directory.path,
             "memories": roster.memories(of: agent.id).map(\.path)]
        }
        if let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Scripting (test mode): one of the agent views over the key window.
    private func showAgentSheet(_ kind: String, roster: AgentRoster) {
        guard let window = keyController?.window else { return }
        switch kind {
        case "new":
            AgentSheets.present(on: window) { dismiss in
                NewAgentSheet(roster: roster) { _ in dismiss() }
            }
        case "info":
            guard let agent = roster.agents.first else { return }
            AgentSheets.present(on: window) { dismiss in
                AgentInfoSheet(roster: roster, agentID: agent.id, openFile: { [weak self] in _ = self?.keyController?.open(url: $0) },
                               dismiss: dismiss)
            }
        case "picker":
            guard let view = window.contentView else { return }
            let selected = Set(roster.agents.prefix(1).map(\.id))
            AgentSheets.popover(AgentPickerMenu(roster: roster, selected: .constant(selected), onToggle: { _ in },
                                                onCreate: {}, onInfo: { _ in }),
                                relativeTo: NSRect(x: view.bounds.midX - 15, y: view.isFlipped ? 40 : view.bounds.maxY - 70, width: 30, height: 30),
                                of: view, edge: view.isFlipped ? .maxY : .minY)
        case "avatars":
            // The empty "add" circle, then stacks of one agent to all of them.
            AgentSheets.present(on: window) { _ in AgentAvatarGallery(roster: roster) }
        default: break
        }
    }

    /// Scripting: retries every quarter second until the article has loaded.
    private func viewLeadImage(caption: String?, attempts: Int) {
        guard attempts > 0 else { return }
        if let page = keyController?.currentDocument.wiki, let article = page.article {
            if let image = article.leadImage {
                page.viewer = ViewerItem(image: image, caption: caption.map { AttributedString($0) } ?? article.leadCaption)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in viewLeadImage(caption: caption, attempts: attempts - 1) }
    }

    /// Scripting: retries every quarter second until the article has loaded.
    private func openWikiSearch(_ query: String, attempts: Int) {
        guard attempts > 0 else { return }
        if let controller = keyController, controller.currentDocument.wiki?.article != nil {
            controller.expandWikiSearch()
            controller.wikiSearch.query = query
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in openWikiSearch(query, attempts: attempts - 1) }
    }

    private typealias CreateWindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static func windowImage(_ window: NSWindow) -> CGImage? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateWindowImage.self)
        // SceneKit doesn't draw into a window hidden behind others (as test
        // windows are): 3D views show a still of their scene meanwhile.
        let restore = ModelSceneView.showStills(in: window)
        defer { restore() }
        let restoreVideo = PlaybackStills.show(in: window)
        defer { restoreVideo() }
        // kCGWindowListOptionIncludingWindow = 1 << 3; kCGWindowImageBoundsIgnoreFraming = 1 << 0
        return create(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()
    }

    /// Scripting: steps the window's width from `from` to `to` and back,
    /// laying out and drawing each step at once (one step per run loop
    /// turn, so deferred work such as table scroller placement runs
    /// between steps), timing each, as a live resize would.
    static func resizeSweep(_ window: NSWindow, from: Double, to: Double, steps: Int) {
        let widths = (0...steps).map { from + (to - from) * Double($0) / Double(steps) }
        let sequence = widths + widths.reversed().dropFirst()
        var times: [Double] = []
        let start = CACurrentMediaTime()
        func step(_ index: Int) {
            guard index < sequence.count else {
                let total = CACurrentMediaTime() - start
                let sorted = times.sorted()
                func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
                var out = times.enumerated().map { String(format: "step %d width %.0f %.2f ms", $0, sequence[$0], $1 * 1000) }
                out.append(String(format: "steps %d p50 %.2f ms p95 %.2f ms max %.2f ms; wall %.1f ms (%.2f ms a step incl. deferred work)",
                                  times.count, percentile(0.5) * 1000, percentile(0.95) * 1000, (sorted.last ?? 0) * 1000,
                                  total * 1000, total * 1000 / Double(times.count)))
                let path = ProcessInfo.processInfo.environment["CATALOG_RESIZE_LOG"]
                    ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("catalog-resize.log")
                try? out.joined(separator: "\n").appending("\n").write(toFile: path, atomically: true, encoding: .utf8)
                return
            }
            var frame = window.frame
            frame.size.width = sequence[index]
            let begin = CACurrentMediaTime()
            window.setFrame(frame, display: true)
            window.displayIfNeeded()
            times.append(CACurrentMediaTime() - begin)
            DispatchQueue.main.async { step(index + 1) }
        }
        step(0)
    }

    /// Scripting: a trackpad gesture (began, changes, ended, momentum)
    /// delivered through `window.sendEvent`, as a real one is.
    static func swipe(in window: NSWindow, at point: NSPoint, dx: Int32, dy: Int32) {
        // A window-less event's location reads back as its window point.
        let flipped = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        var steps: [(Int64, Int64, Int32, Int32)] = [(128, 0, 0, 0), (1, 0, 0, 0)]
        steps += Array(repeating: (2, 0, dx, dy), count: 15)
        steps += [(4, 0, 0, 0), (0, 1, dx, dy)]
        steps += Array(repeating: (0, 2, dx, dy), count: 8)
        steps += [(0, 3, 0, 0)]
        for (index, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.016) {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                       wheel1: step.3, wheel2: step.2, wheel3: 0) else { return }
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: step.0)
                cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: step.1)
                cg.location = flipped
                if let event = NSEvent(cgEvent: cg) {
                    window.sendEvent(event)
                    if let path = ProcessInfo.processInfo.environment["CATALOG_SCROLL_LOG"],
                       let log = FileHandle(forWritingAtPath: path) {
                        log.seekToEndOfFile()
                        let hit = window.contentView.flatMap { $0.hitTest($0.convert(event.locationInWindow, from: nil)) }
                        let state = (window.windowController as? EditorWindowController)?.scrollState() ?? ""
                        log.write("step \(index) dx=\(event.scrollingDeltaX) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") \(state)\n".data(using: .utf8)!)
                    }
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Flags whose next argument is a value, not a file to open.
    static let valueFlags: Set<String> = EditorScripting.valueFlags.union(NoteToolScripting.valueFlags).union(["--snapshot", "--snapshot-delay", "--wiki", "--ask", "--scroll", "--caret", "--assistant-model", "--theme", "--browse", "--view-zoom", "--view-caption", "--wiki-search", "--snapshot-frames", "--snapshot-interval", "--frame", "--transcript", "--swipe", "--resize-sweep", "--mcp-servers", "--lightbox", "--agent-sheet", "--agents-dump", "--send", "--draft", "--video-time", "--document-apps"])
        .union(TimelineHarness.valueFlags)
        .union(InboundMCPServer.valueFlags)
        .union(ProHandoff.valueFlags)
        .union(AgentPermissionScripting.valueFlags)
        .union(WorkspaceScripting.valueFlags)
        .union(SpreadsheetPane.valueFlags)
        .union(QuietChatScripting.valueFlags)
        .union(SidebarScripting.valueFlags)
        .union(SidebarDropScripting.valueFlags)
        .union(AppearanceScripting.valueFlags)
        .union(TypingScripting.valueFlags)
        .union(CloudScripting.valueFlags)

    /// AppKit also delivers path-like launch arguments here, including flag
    /// values such as the --snapshot output path (which doesn't exist yet).
    private static let flagValues: Set<String> = {
        let args = CommandLine.arguments
        return Set(args.indices.dropLast().filter { valueFlags.contains(args[$0]) }.map { args[$0 + 1] })
    }()

    /// Paths given on the command line, which launch already opens; AppKit
    /// delivers each once more here, which would open a second window.
    private var launchPaths = Set(CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        .map { URL(fileURLWithPath: $0).standardizedFileURL.path })

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        if Self.flagValues.contains(filename) || launchPaths.remove(URL(fileURLWithPath: filename).standardizedFileURL.path) != nil { return true }
        let controller = keyController ?? makeWindow()
        return controller.open(url: URL(fileURLWithPath: filename))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit never prompts: named documents flush to their files, untitled
        // buffers persist as recovery drafts and reappear next launch. Only
        // if a draft cannot be written do we fall back to save/discard.
        for controller in controllers where !controller.persistAllDrafts() {
            guard controller.resolveAllUnsavedChanges() else { return .terminateCancel }
        }
        VideoEditorWindows.shared.prepareForQuit()
        if !controllers.isEmpty { sessionChanged() }
        return .terminateNow
    }

    /// Windows share the assistant, so its replies stop only with the app.
    func applicationWillTerminate(_ notification: Notification) {
        let store = AgentStore.shared
        let running = store.conversations.filter(\.isResponding)
        store.stopAll()
        // Replies cut off by quitting are saved as stopped.
        store.flush()
        running.forEach(store.save)
        store.archive?.waitForWrites()
    }

    // MARK: - Windows

    private var cascadePoint = NSPoint.zero

    @discardableResult
    func makeWindow(documents: [Document] = [], frame frameString: String? = nil) -> EditorWindowController {
        // A new window opens on the home page: Wikipedia, a folder, a file,
        // or a blank note. Opening anything replaces it.
        let documents = documents.isEmpty ? [Document(wiki: WikiPage(style: .home))] : documents
        let controller = EditorWindowController(documents: documents, app: self)
        if let frameString, let window = controller.window {
            var frame = NSRectFromString(frameString)
            if frame.width > 100 {
                if let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main {
                    frame = window.constrainFrameRect(frame, to: screen)
                }
                window.setFrame(frame, display: false)
            }
        } else if let window = controller.window {
            // TextEdit-style cascade; AppKit keeps the result on screen.
            cascadePoint = window.cascadeTopLeft(from: cascadePoint)
        }
        controllers.append(controller)
        controller.showWindow(nil)
        sessionChanged()
        return controller
    }

    @objc func newWindow(_ sender: Any?) {
        makeWindow()
    }

    func windowClosed(_ controller: EditorWindowController) {
        controllers.removeAll { $0 === controller }
        // Keep the stored session when the last window goes (the app is
        // quitting) so the next launch restores it.
        if !controllers.isEmpty { sessionChanged() }
    }

    /// Moves a tab, document intact, into `target` at `targetIndex`, else
    /// into a new window the size of its old one: placed so the tab lands
    /// under `cursor` (held `grab` from its top-left), or cascaded. The
    /// last tab never moves, so no window is left empty.
    @discardableResult
    func moveTab(from source: EditorWindowController, at index: Int,
                 to target: EditorWindowController? = nil, targetIndex: Int = .max,
                 cursor: NSPoint? = nil, grab: NSPoint = .zero) -> EditorWindowController? {
        guard target !== source, let sourceFrame = source.window?.frame,
              let doc = source.removeDocument(at: index) else { return nil }
        if let target {
            target.insertDocument(doc, at: targetIndex)
            target.window?.makeKeyAndOrderFront(nil)
            return target
        }
        let controller = makeWindow(documents: [doc], frame: NSStringFromRect(sourceFrame.offsetBy(dx: 24, dy: -24)))
        controller.switchWorkspace(to: source.spaceID)
        // A note from the open folder keeps its sidebar, so links and
        // references resolve as they did.
        if let workspace = source.workspace, let path = doc.url?.standardizedFileURL.pathComponents,
           path.starts(with: workspace.root.standardizedFileURL.pathComponents) {
            controller.restoreWorkspace(root: workspace.root, collapsed: source.sidebarCollapsed,
                                        width: source.sidebarWidth)
        }
        if let cursor, let window = controller.window {
            window.contentView?.layoutSubtreeIfNeeded()
            let tab = controller.tabBar.tabOffset(at: 0)
            var frame = window.frame
            frame.origin = NSPoint(x: cursor.x - tab.x - grab.x, y: cursor.y + tab.y + grab.y - frame.height)
            let screen = NSScreen.screens.first { $0.frame.contains(cursor) } ?? window.screen
            window.setFrame(screen.map { window.constrainFrameRect(frame, to: $0) } ?? frame, display: false)
        }
        controller.restoreScroll(of: doc)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    /// The tab strip of the Catalog window frontmost at `screenPoint`,
    /// unless another window covers it there.
    func tabBar(at screenPoint: NSPoint, excluding source: EditorWindowController) -> TabBarView? {
        for window in NSApp.orderedWindows where window.isVisible && !window.ignoresMouseEvents {
            guard window.frame.contains(screenPoint) else { continue }
            guard window !== source.window, let controller = controllers.first(where: { $0.window === window }),
                  controller.tabBar.stripContains(screenPoint) else { return nil }
            return controller.tabBar
        }
        return nil
    }

    /// Focuses the tab holding `url` in any window, if it is already open.
    func focusExisting(url: URL) -> Bool {
        for controller in controllers where controller.focus(url: url) {
            addRecentFile(url)
            return true
        }
        return false
    }

    // MARK: - Fallbacks when no editor window is key (e.g. settings panel)

    @objc func newTab(_ sender: Any?) {
        if let keyController { keyController.newTab(sender) } else { makeWindow() }
    }

    @objc func newWikiTab(_ sender: Any?) {
        if let keyController { keyController.newWikiTab(sender) } else { makeWindow().newWikiTab(sender) }
    }

    @objc func toggleAgent(_ sender: Any?) {
        (keyController ?? makeWindow()).toggleAgent(sender)
    }

    @objc func closeTab(_ sender: Any?) {
        if let settingsWindow = settings?.window, NSApp.keyWindow === settingsWindow {
            settingsWindow.close()
            return
        }
        keyController?.closeTab(sender)
    }

    @objc func openDocument(_ sender: Any?) {
        (keyController ?? makeWindow()).openDocument(sender)
    }

    @objc func openFolder(_ sender: Any?) {
        (keyController ?? makeWindow()).openFolder(sender)
    }

    /// File > New Video Project.
    @objc func newVideoProject(_ sender: Any?) {
        VideoEditorWindows.shared.newProject(workspace: keyController?.workspace?.root)
    }

    // MARK: - Recent files

    private var recentFiles: [String] {
        get { AppState.defaults.stringArray(forKey: "recentFiles") ?? [] }
        set { AppState.defaults.set(Array(newValue.prefix(12)), forKey: "recentFiles") }
    }

    var recentFileURLs: [URL] {
        recentFiles.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    func addRecentFile(_ url: URL) {
        var list = recentFiles.filter { $0 != url.path }
        list.insert(url.path, at: 0)
        recentFiles = list
        RecentTimes.touch("file:" + url.path)
    }

    func recentFileRenamed(from oldURL: URL, to newURL: URL) {
        recentFiles = recentFiles.filter { $0 != oldURL.path }
        addRecentFile(newURL)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === openRecentMenu else { return }
        menu.removeAllItems()
        let files = recentFiles.filter { FileManager.default.fileExists(atPath: $0) }
        for path in files {
            let item = NSMenuItem(title: (path as NSString).lastPathComponent,
                                  action: #selector(openRecentFile(_:)), keyEquivalent: "")
            item.representedObject = path
            item.toolTip = path
            menu.addItem(item)
        }
        if files.isEmpty {
            let empty = menu.addItem(withTitle: "No Recent Files", action: nil, keyEquivalent: "")
            empty.isEnabled = false
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear Menu", action: #selector(clearRecentFiles(_:)), keyEquivalent: "")
    }

    @objc private func openRecentFile(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        (keyController ?? makeWindow()).open(url: URL(fileURLWithPath: path))
    }

    @objc func clearRecentFiles(_ sender: Any?) {
        recentFiles = []
    }

    // MARK: - Session

    func sessionChanged() {
        let entries: [[String: Any]] = controllers.compactMap { controller in
            let files = controller.documents.compactMap { $0.url?.path }
            // Every tab in order: files by path, Wikipedia pages by article.
            let tabs: [[String: String]] = controller.documents.compactMap { doc in
                if let path = doc.url?.path { return ["file": path] }
                if let page = doc.wiki, !doc.isPlaceholder {
                    return ["wiki": page.article?.title ?? page.route.map { $0.isRandom ? "" : $0.query } ?? ""]
                }
                return nil
            }
            guard !tabs.isEmpty || controller.workspace != nil, let window = controller.window else { return nil }
            let currentTab: [String: String] = {
                let doc = controller.currentDocument
                if let path = doc.url?.path { return ["file": path] }
                if let page = doc.wiki { return ["wiki": page.article?.title ?? page.route?.query ?? ""] }
                return [:]
            }()
            return [
                "files": files,
                "tabs": tabs,
                "currentTab": currentTab,
                "agentOpen": controller.agentOpen,
                "agentDocked": controller.agentPrefersDocked,
                "agentWidth": Double(controller.agentWidth),
                "current": controller.currentDocument.url?.path ?? "",
                "frame": NSStringFromRect(window.frame),
                "workspace": controller.workspace?.root.path ?? "",
                "space": controller.spaceID?.uuidString ?? "",
                "sidebarCollapsed": controller.sidebarCollapsed,
                "sidebarWidth": Double(controller.sidebarWidth),
            ]
        }
        AppState.defaults.set(entries, forKey: "sessionWindows")
    }

    private func restoreSession(_ savedWindows: [[String: Any]]) {
        for entry in savedWindows {
            let files = (entry["files"] as? [String] ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
            // Older sessions list only files.
            let tabs = (entry["tabs"] as? [[String: String]] ?? files.map { ["file": $0] }).filter { tab in
                if let path = tab["file"] { return FileManager.default.fileExists(atPath: path) }
                return tab["wiki"] != nil
            }
            guard !tabs.isEmpty || !(entry["workspace"] as? String ?? "").isEmpty else { continue }
            let controller = makeWindow(frame: entry["frame"] as? String)
            // No workspace saved, or one since deleted (or dissolved by the
            // version 2 upgrade): the window is Local, on its saved folder.
            controller.switchWorkspace(to: (entry["space"] as? String).flatMap(UUID.init(uuidString:))
                .flatMap { WorkspaceGroupStore.shared.workspace($0)?.id })
            for tab in tabs {
                if let path = tab["file"] { controller.restoreTab(url: URL(fileURLWithPath: path)) }
                else if let title = tab["wiki"] { controller.restoreWikiTab(title: title) }
            }
            // Without a saved folder (or if it's gone), the sidebar browses ~/Documents.
            let root = (entry["workspace"] as? String).flatMap { $0.isEmpty || !FileManager.default.fileExists(atPath: $0) ? nil : $0 }
            controller.restoreWorkspace(root: root.map { URL(fileURLWithPath: $0) },
                                        collapsed: entry["sidebarCollapsed"] as? Bool ?? (root == nil),
                                        width: CGFloat(entry["sidebarWidth"] as? Double ?? 220))
            if let currentTab = entry["currentTab"] as? [String: String], let title = currentTab["wiki"],
               let index = controller.documents.firstIndex(where: { doc in
                   guard let page = doc.wiki else { return false }
                   return page.article?.title == title || page.route?.query == title
               }) {
                controller.switchTab(to: index)
            } else if let currentPath = entry["current"] as? String,
               let index = controller.documents.firstIndex(where: { $0.url?.path == currentPath }) {
                controller.switchTab(to: index)
            }
            if entry["agentOpen"] as? Bool == true {
                controller.setAgentOpen(true, width: CGFloat(entry["agentWidth"] as? Double ?? 330),
                                       docked: entry["agentDocked"] as? Bool ?? true)
            }
        }
        // Legacy single-window session from earlier builds.
        if controllers.isEmpty {
            let paths = (AppState.defaults.stringArray(forKey: "sessionFiles") ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
            guard !paths.isEmpty else { return }
            let controller = makeWindow()
            for path in paths { controller.open(url: URL(fileURLWithPath: path)) }
        }
    }

    /// Reopens drafts the previous run left behind (crash, force-quit, or a
    /// quit with untitled buffers). Session restore has already run, so named
    /// files that are open again picked their drafts up in open(url:).
    private func restoreRecoveredDrafts() {
        for entry in RecoveryStore.loadAll() {
            if let path = entry.path {
                let url = URL(fileURLWithPath: path)
                let isOpen = controllers.contains { c in c.documents.contains { $0.url == url } }
                guard !isOpen else { continue }
                if FileManager.default.fileExists(atPath: path) {
                    (keyController ?? makeWindow()).open(url: url)
                } else if !entry.content.isEmpty {
                    // The file vanished; keep the words as an untitled draft.
                    var orphan = entry
                    orphan.path = nil
                    orphan.title = url.deletingPathExtension().lastPathComponent
                    (keyController ?? makeWindow()).adoptRecoveredDraft(orphan)
                } else {
                    RecoveryStore.remove(id: entry.id)
                }
            } else if entry.content.isEmpty {
                RecoveryStore.remove(id: entry.id)
            } else {
                (keyController ?? makeWindow()).adoptRecoveredDraft(entry)
            }
        }
    }

    // MARK: - Settings & font

    @objc func openCloud(_ sender: Any?) { CloudWindow.show() }

    @objc func openSettings(_ sender: Any?) {
        if settings == nil {
            settings = SettingsWindowController { [weak self] in self?.applyFontChangeEverywhere() }
        }
        settings?.show()
    }

    private func applyFontChangeEverywhere() {
        controllers.forEach { $0.applyFontChange() }
    }

    @objc func increaseFontSize(_ sender: Any?) { adjustFontSize(by: 2) }
    @objc func decreaseFontSize(_ sender: Any?) { adjustFontSize(by: -2) }

    private func adjustFontSize(by delta: CGFloat) {
        // On a Wikipedia page, ⌘= / ⌘− size the article text instead.
        if keyController?.currentDocument.kind == .wiki {
            WikiTheme.adjustFontSize(by: delta / 2)
            return
        }
        Theme.fontSize = min(max(Theme.fontSize + delta, 10), 64)
        applyFontChangeEverywhere()
    }
}
