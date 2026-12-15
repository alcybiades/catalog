import AppKit

/// Scripting for checking the editor without input events (see AGENTS.md).
/// `--video-editor <media or .cve>` opens it; once its media has loaded and
/// a first frame shows, the `--editor-…` steps run in the order given:
///
/// - `--editor-seek <frame>`, `--editor-play`, `--editor-pause`,
///   `--editor-rate <r>` (shuttle to ±1/2/4/8), `--editor-wait <seconds>`;
/// - `--editor-scrub <from>,<to>,<seconds>`: a synthetic scrub through the
///   transport at 120 pointer steps a second;
/// - `--editor-apply '<EditCommand JSON>'` (repeatable);
/// - `--editor-select <clip id|first|all>`, `--editor-crop` (crop handles),
///   `--editor-zoom fit|50|100|200`, `--editor-fullscreen`,
///   `--editor-inspector-hidden`, `--assistant-docked`;
/// - `--editor-export <path>` (exports through the sheet),
///   `--editor-export-sheet` (shows it without starting);
/// - `--editor-send "Text"` (test mode, repeatable): sends it from the
///   window's docked assistant and waits for the reply to finish;
/// - `--editor-mcp-info <file>` (test mode): once ready, writes the assistant
///   tools' MCP endpoint as JSON (`url`, `port`, `token`, and the `claude`
///   arguments and environment a run from this window would use), so a
///   script can drive the editor over HTTP;
/// - `--editor-quit-after <seconds>` (test mode): quits that long after launch.
/// - The timeline in the window: `--editor-timeline-zoom <pixels a second|fit>`,
///   `--editor-timeline-scrub <from>,<to>,<seconds>` (the ruler dragged by
///   synthetic pointer events through the timeline's own handlers, so through
///   the transport), `--editor-timeline-trim "<clip id>,head|tail,<frames>[,ripple]"`
///   (a trim left in progress), `--editor-timeline-sweep` (the harness's
///   scroll-and-zoom sweep, waited for; `CATALOG_TIMELINE_LOG` logs it).
@MainActor enum EditorScripting {
    static let valueFlags: Set<String> = ["--video-editor", "--editor-seek", "--editor-apply", "--editor-scrub", "--editor-export",
                                          "--editor-wait", "--editor-select", "--editor-zoom", "--editor-quit-after", "--editor-rate",
                                          "--editor-timeline-zoom", "--editor-timeline-scrub", "--editor-timeline-trim",
                                          "--editor-mcp-info", "--editor-send"]
    private static let steps: Set<String> = valueFlags.union(["--editor-play", "--editor-pause", "--editor-fullscreen", "--editor-crop",
                                                               "--editor-export-sheet", "--editor-inspector-hidden", "--assistant-docked",
                                                               "--editor-timeline-sweep"])

    static func run(_ args: [String]) {
        guard let index = args.firstIndex(of: "--video-editor"), args.indices.contains(index + 1) else { return }
        let url = URL(fileURLWithPath: args[index + 1])
        if AppState.isTesting, let seconds = value(after: "--editor-quit-after", in: args).flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                EditorLog.shared.log("script", "quit")
                for controller in VideoEditorWindows.shared.controllers { controller.exportSheet?.dismiss() }
                EditorLog.shared.flushSynchronously()
                NSApp.terminate(nil)
            }
        }
        VideoEditorWindows.shared.open(url, workspace: url.deletingLastPathComponent()) { controller in
            guard let controller else { return }
            Task { await perform(args, on: controller) }
        }
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }

    private static func perform(_ args: [String], on controller: VideoEditorWindowController) async {
        let session = controller.session, engine = controller.engine
        if args.contains("--editor-inspector-hidden"), !controller.inspector.isHidden { controller.toggleInspector(nil) }
        if args.contains("--assistant-docked") || args.contains("--assistant") { controller.setAgentOpen(true) }
        await session.waitForMedia()
        // The first frame (or a moment, for an empty timeline).
        let ready = Date()
        while engine.built?.duration ?? .zero == .zero || controller.engine.renderer.currentSourceLane == nil, Date().timeIntervalSince(ready) < 3 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .milliseconds(300))
        if AppState.isTesting, let path = value(after: "--editor-mcp-info", in: args) {
            await writeMCPInfo(for: controller, to: URL(fileURLWithPath: path))
        }
        EditorLog.shared.log("script", "ready")
        // `--editor-handoff-sheet resolve|fcp|file` shows the Open in… sheet (docs/pro-handoff.md).
        if AppState.isTesting, let name = value(after: "--editor-handoff-sheet", in: args) {
            controller.showHandoffSheet(app: ProApp(name: name))
        }
        var index = 0
        while index < args.count {
            let flag = args[index]
            let value = args.indices.contains(index + 1) ? args[index + 1] : ""
            index += valueFlags.contains(flag) ? 2 : 1
            guard steps.contains(flag) else { continue }
            EditorLog.shared.log("script", "step=\(flag) \(valueFlags.contains(flag) ? value : "")")
            switch flag {
            case "--editor-seek":
                engine.seek(toFrame: Int(value) ?? 0)
                try? await Task.sleep(for: .milliseconds(400))
            case "--editor-play":
                engine.play()
            case "--editor-pause":
                engine.pause()
            case "--editor-rate":
                guard let rate = Double(value), rate != 0 else { engine.pause(); continue }
                engine.pause()
                var presses = 1, magnitude = 1.0
                while magnitude < abs(rate), presses < 4 { magnitude *= 2; presses += 1 }
                for _ in 0..<presses { engine.shuttle(direction: rate < 0 ? -1 : 1) }
            case "--editor-wait":
                try? await Task.sleep(for: .seconds(Double(value) ?? 1))
            case "--editor-scrub":
                let parts = value.split(separator: ",").compactMap { Double($0) }
                guard parts.count == 3 else { continue }
                await scrub(engine, from: parts[0], to: parts[1], seconds: parts[2])
                try? await Task.sleep(for: .milliseconds(300))
            case "--editor-apply":
                do {
                    let command = try JSONDecoder().decode(EditCommand.self, from: Data(value.utf8))
                    let result = try session.apply(command)
                    EditorLog.shared.log("apply", "ok changed=\(result.changed.count) created=\(result.created.count)")
                } catch {
                    EditorLog.shared.log("apply", "error=\"\(error.localizedDescription)\"")
                }
                try? await Task.sleep(for: .milliseconds(500))
            case "--editor-select":
                let project = session.project
                let all = project.trackAddresses.flatMap { project[track: $0].clips.map(\.id) }
                switch value {
                case "all": session.selection.clips = Set(all)
                case "first": session.selection.clips = Set(project.videoTracks.first?.clips.first.map { [$0.id] } ?? [])
                default: session.selection.clips = [value]
                }
                controller.viewer.overlay.refresh()
            case "--editor-crop":
                controller.viewer.transport.isCropMode = true
            case "--editor-zoom":
                controller.viewer.zoom = ["50": .half, "100": .actual, "200": .double][value] ?? .fit
            case "--editor-fullscreen":
                controller.viewer.toggleFullScreen()
                try? await Task.sleep(for: .milliseconds(500))
            case "--editor-export":
                controller.showExportSheet(autostartTo: URL(fileURLWithPath: value))
            case "--editor-timeline-zoom", "--editor-timeline-scrub", "--editor-timeline-trim", "--editor-timeline-sweep":
                await timelineStep(flag, value, controller: controller)
            case "--editor-send":
                guard AppState.isTesting else { continue }
                controller.setAgentOpen(true)
                controller.agent.send(value)
                let deadline = Date().addingTimeInterval(900)
                try? await Task.sleep(for: .seconds(1))
                while controller.agent.isResponding, Date() < deadline { try? await Task.sleep(for: .milliseconds(250)) }
                EditorLog.shared.log("script", "replied")
            case "--editor-export-sheet":
                controller.showExportSheet(autostartTo: nil)
                try? await Task.sleep(for: .milliseconds(300))
                EditorLog.shared.log("script", "sheet=\(controller.window?.attachedSheet.map { "\($0.frame.size)" } ?? "none")")
            default:
                break
            }
        }
        EditorLog.shared.log("script", "done")
    }

    private static func timelineStep(_ flag: String, _ value: String, controller: VideoEditorWindowController) async {
        let timeline = controller.timeline
        switch flag {
        case "--editor-timeline-zoom":
            if let pps = Double(value) { timeline.pixelsPerSecond = pps } else { timeline.zoomToFit() }
        case "--editor-timeline-scrub":
            let parts = value.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 3 else { return }
            await rulerScrub(timeline, from: parts[0], to: parts[1], seconds: parts[2])
            try? await Task.sleep(for: .milliseconds(300))
        case "--editor-timeline-trim":
            let parts = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, let frames = Int(parts[2]) else { return }
            timeline.stageTrim(clip: parts[0], edge: parts[1] == "head" ? .head : .tail, deltaFrames: frames,
                               ripple: parts.count > 3 && parts[3] == "ripple")
        case "--editor-timeline-sweep":
            let sweep = TimelineSweep(timeline: timeline, logPath: ProcessInfo.processInfo.environment["CATALOG_TIMELINE_LOG"])
            TimelineHarness.sweep = sweep
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                sweep.onFinish = { done.resume() }
                sweep.start()
            }
        default:
            break
        }
    }

    /// The ruler dragged from one frame to another at 120 pointer events a
    /// second, through the timeline's mouse handlers (events are made, not posted).
    static func rulerScrub(_ timeline: TimelineView, from: Double, to: Double, seconds: Double) async {
        guard let window = timeline.window else { return }
        func event(_ type: NSEvent.EventType, frame: Double) -> NSEvent? {
            let x = timeline.scale.x(ofFrame: Int(frame.rounded()))
            let point = timeline.ruler.convert(NSPoint(x: x, y: timeline.ruler.bounds.midY), to: nil)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = event(.leftMouseDown, frame: from) else { return }
        timeline.rulerMouseDown(down)
        let start = Date()
        while true {
            let t = min(1, Date().timeIntervalSince(start) / max(seconds, 0.01))
            if let drag = event(.leftMouseDragged, frame: from + (to - from) * t) { timeline.rulerMouseDragged(drag) }
            if t >= 1 { break }
            try? await Task.sleep(for: .milliseconds(8))
        }
        if let up = event(.leftMouseUp, frame: to) { timeline.rulerMouseUp(up) }
    }

    /// The assistant tools' endpoint for this window, and the Claude Code
    /// command line a run from it would use, for scripts (test mode).
    static func writeMCPInfo(for controller: VideoEditorWindowController, to url: URL) async {
        let hub = EditorAgentHub.shared
        let target = hub.register(controller.session)
        do {
            let server = try await hub.resolvedServer(for: target)
            let launch = MCPLaunch(servers: [server])
            let systemPrompt = AgentCLIPrompt.instructions + "\n\n" + EditorAgentHub.instructions(for: .claudeCode(model: "sonnet"))
            let claude = ClaudeCodeRunner.arguments(model: "sonnet", sessionID: nil, extraDirectory: nil, systemPrompt: systemPrompt, mcp: launch)
            let codex = launch.codex()
            let info: [String: Any] = [
                "url": server.server.url, "port": Int(hub.port ?? 0), "token": hub.token, "target": target.id,
                "project": controller.session.fileURL?.path ?? NSNull(),
                // The <video_project> summary a message from this window carries.
                "context": EditorAssistantContext.describe(controller.session, title: controller.displayName),
                "claude": ["arguments": claude.arguments, "environment": claude.environment],
                "codex": ["arguments": codex.arguments, "environment": codex.environment],
            ]
            let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
            EditorLog.shared.log("script", "mcp port=\(hub.port ?? 0)")
        } catch {
            EditorLog.shared.log("script", "mcp error=\"\(error.localizedDescription)\"")
        }
    }

    /// A pointer dragging the playhead from one frame to another, at 120 steps a second.
    static func scrub(_ engine: EditorTransport, from: Double, to: Double, seconds: Double) async {
        engine.beginScrub()
        let start = Date()
        while true {
            let t = min(1, Date().timeIntervalSince(start) / max(seconds, 0.01))
            engine.scrub(toFrame: Int((from + (to - from) * t).rounded()))
            if t >= 1 { break }
            try? await Task.sleep(for: .milliseconds(8))
        }
        engine.endScrub()
    }
}
