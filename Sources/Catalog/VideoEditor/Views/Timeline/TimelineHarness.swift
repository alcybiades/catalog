import AppKit
import AVFoundation
import CoreText

/// A bare window with only the timeline above the inspector, on a headless
/// session, for checking them in test mode before (and apart from) the
/// editor window. See AGENTS.md for the flags.
@MainActor
enum TimelineHarness {
    /// Flags whose next argument is a value (so AppKit's open-file pass skips it).
    nonisolated static let valueFlags: Set<String> = [
        "--timeline-harness", "--timeline-fixture", "--timeline-zoom", "--timeline-scroll", "--timeline-scroll-y", "--timeline-select",
        "--timeline-apply", "--timeline-apply-delay", "--timeline-drag", "--timeline-trim", "--timeline-tool", "--timeline-quit-after",
        "--timeline-size", "--timeline-playhead", "--timeline-heights",
    ]

    private static var window: NSWindow?
    private static var session: EditorSession?
    private static var timeline: TimelineView?
    static var sweep: TimelineSweep?

    /// Opens the harness if the launch asked for it; true when it did.
    static func launchIfRequested() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        func value(_ flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
            return args[index + 1]
        }
        let path = value("--timeline-harness")
        let fixtureCount = value("--timeline-fixture").flatMap(Int.init)
        guard path != nil || fixtureCount != nil else { return false }
        Task { @MainActor in
            do {
                let session: EditorSession
                if let fixtureCount {
                    session = EditorSession(project: try await TimelineFixture.project(clips: fixtureCount))
                } else if let path {
                    let url = URL(fileURLWithPath: path)
                    session = url.pathExtension.lowercased() == "cve" ? try EditorSession.open(url) : try await EditorSession.untitled(with: url)
                } else {
                    return
                }
                open(session, args: args, value: value)
            } catch {
                FileHandle.standardError.write("timeline harness: \(error)\n".data(using: .utf8)!)
                NSApp.terminate(nil)
            }
        }
        return true
    }

    private static func open(_ session: EditorSession, args: [String], value: @escaping (String) -> String?) {
        self.session = session
        var size = NSSize(width: 1440, height: 860)
        if let parts = value("--timeline-size")?.split(separator: ",").compactMap({ Double($0) }), parts.count == 2 {
            size = NSSize(width: parts[0], height: parts[1])
        }
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Timeline — \(session.fileURL?.lastPathComponent ?? "Fixture")"
        window.isReleasedWhenClosed = false
        window.appearance = Theme.palette.appearance
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let timeline = TimelineView(session: session)
        let inspector = InspectorView(session: session)
        let inspectorHeight: CGFloat = 270
        timeline.frame = NSRect(x: 0, y: inspectorHeight, width: size.width, height: size.height - inspectorHeight)
        timeline.autoresizingMask = [.width, .height]
        inspector.frame = NSRect(x: 0, y: 0, width: size.width, height: inspectorHeight)
        inspector.autoresizingMask = [.width, .maxYMargin]
        content.addSubview(timeline)
        content.addSubview(inspector)
        window.contentView = content
        if let pps = value("--timeline-zoom").flatMap(Double.init) { timeline.initialPixelsPerSecond = pps }
        if let seconds = value("--timeline-scroll").flatMap(Double.init) { timeline.initialScrollSeconds = seconds }
        if let heights = value("--timeline-heights").flatMap(Double.init) {
            for track in session.project.videoTracks + session.project.audioTracks { timeline.trackHeights[track.id] = CGFloat(heights) }
            timeline.rebuildLayout()
        }
        self.window = window
        self.timeline = timeline
        if AppState.isTesting { window.orderBack(nil) } else { window.makeKeyAndOrderFront(nil) }
        window.makeFirstResponder(timeline)
        if let frame = value("--timeline-playhead").flatMap(Int.init) { session.playhead = frame }
        if let tool = value("--timeline-tool") { session.tool = tool == "blade" ? .blade : .selection }
        if let list = value("--timeline-select") { session.selection = selection(list, in: session.project) }
        if let offset = value("--timeline-scroll-y").flatMap(Double.init) {
            DispatchQueue.main.async { timeline.scrollY = CGFloat(offset); timeline.clampScroll() }
        }

        // Staged gestures, for snapshots of a drag in progress.
        if let spec = value("--timeline-drag") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { stageDrag(spec, timeline: timeline, session: session) }
        }
        if let spec = value("--timeline-trim") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { stageTrim(spec, timeline: timeline, session: session) }
        }

        // Commands applied after launch, one a second, so their animation can be captured.
        let applyDelay = value("--timeline-apply-delay").flatMap(Double.init) ?? 1.5
        let commands = args.indices.dropLast().filter { args[$0] == "--timeline-apply" }.map { args[$0 + 1] }
        for (offset, json) in commands.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + applyDelay + Double(offset)) {
                let resolved = resolveTokens(json, in: session.project)
                do {
                    let command = try JSONDecoder().decode(EditCommand.self, from: Data(resolved.utf8))
                    log(String(format: "%.3f applying %@", CACurrentMediaTime(), command.op))
                    try session.apply(command)
                } catch {
                    log("apply failed: \(error)")
                }
            }
        }

        if args.contains("--timeline-sweep") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let sweep = TimelineSweep(timeline: timeline, logPath: ProcessInfo.processInfo.environment["CATALOG_TIMELINE_LOG"])
                self.sweep = sweep
                sweep.start()
            }
        }

        if let outPath = value("--snapshot") {
            let delay = Double(value("--snapshot-delay") ?? "") ?? 2
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                snapshot(window, to: outPath)
                if let frames = value("--snapshot-frames").flatMap(Int.init), frames > 0 {
                    let interval = Double(value("--snapshot-interval") ?? "") ?? 0.1
                    for frame in 1...frames {
                        DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(frame)) {
                            snapshot(window, to: (outPath as NSString).deletingPathExtension + "-f\(frame).png")
                        }
                    }
                }
            }
        }
        if let seconds = value("--timeline-quit-after").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    // MARK: Scripting helpers

    /// Every clip in a stable order: tracks V1, V2…, A1, A2…, each by start.
    static func orderedClips(_ project: Project) -> [Clip] {
        project.trackAddresses.flatMap { project[track: $0].clips }
    }

    static func orderedTransitions(_ project: Project) -> [Transition] {
        project.trackAddresses.flatMap { project[track: $0].transitions }
    }

    /// "0,3,5" selects clips by index; "t0" a transition.
    static func selection(_ list: String, in project: Project) -> EditorSelection {
        let clips = orderedClips(project), transitions = orderedTransitions(project)
        var selection = EditorSelection()
        for token in list.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if token.hasPrefix("t"), let index = Int(token.dropFirst()), transitions.indices.contains(index) {
                selection.transitions.insert(transitions[index].id)
            } else if let index = Int(token), clips.indices.contains(index) {
                selection.clips.insert(clips[index].id)
            }
        }
        return selection
    }

    /// Replaces `$clipN`, `$transitionN`, `$mediaN` and `$track:NAME` with ids.
    static func resolveTokens(_ json: String, in project: Project) -> String {
        var text = json
        let clips = orderedClips(project), transitions = orderedTransitions(project)
        func replace(_ prefix: String, _ ids: [String]) {
            for (index, id) in ids.enumerated().reversed() { text = text.replacingOccurrences(of: "$\(prefix)\(index)", with: id) }
        }
        replace("clip", clips.map(\.id))
        replace("transition", transitions.map(\.id))
        replace("media", project.media.map(\.id))
        for track in project.videoTracks + project.audioTracks { text = text.replacingOccurrences(of: "$track:\(track.name)", with: track.id) }
        return text
    }

    /// `--timeline-drag "index,deltaFrames[,trackOffset]"`: a move drag left
    /// in progress, snapping as the pointer would.
    private static func stageDrag(_ spec: String, timeline: TimelineView, session: EditorSession) {
        let parts = spec.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let clips = orderedClips(session.project)
        guard parts.count >= 2, clips.indices.contains(parts[0]) else { return }
        timeline.stageMove(clip: clips[parts[0]].id, deltaFrames: parts[1], trackOffset: parts.count > 2 ? parts[2] : 0)
    }

    /// `--timeline-trim "index,head|tail,deltaFrames[,ripple]"`.
    private static func stageTrim(_ spec: String, timeline: TimelineView, session: EditorSession) {
        let parts = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let clips = orderedClips(session.project)
        guard parts.count >= 3, let index = Int(parts[0]), clips.indices.contains(index), let delta = Int(parts[2]) else { return }
        timeline.stageTrim(clip: clips[index].id, edge: parts[1] == "head" ? .head : .tail, deltaFrames: delta, ripple: parts.count > 3 && parts[3] == "ripple")
    }

    static func snapshot(_ window: NSWindow, to path: String) {
        log(String(format: "%.3f snapshot %@", CACurrentMediaTime(), (path as NSString).lastPathComponent))
        if let image = AppDelegate.windowImage(window) {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        } else if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    static func log(_ message: String) {
        guard let path = ProcessInfo.processInfo.environment["CATALOG_TIMELINE_LOG"] else { return }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        handle.seekToEndOfFile()
        handle.write((message + "\n").data(using: .utf8)!)
        try? handle.close()
    }
}

extension TimelineView {
    /// Starts a move drag of `clip` as if the pointer had moved `deltaFrames`
    /// right and `trackOffset` tracks up, and leaves it in progress (scripting).
    func stageMove(clip id: String, deltaFrames: Int, trackOffset: Int) {
        let project = session.project
        guard let plan = MovePlan(project: project, anchor: id, selection: session.selection.clips.contains(id) ? session.selection.clips : [id]),
              let address = project.address(ofClip: id), let row = trackLayout.row(address.track) else { return }
        if !session.selection.clips.contains(id) { session.selection = EditorSelection(clips: plan.group) }
        let snapper = Snapper(project: project, playhead: session.playhead, excluding: plan.group)
        var delta = plan.clampedDelta(deltaFrames)
        snapFrame = nil
        if session.snapping, let snap = snapper.snap(edges: plan.edges.map { $0 + delta }, threshold: Double(Snapper.threshold) / scale.pixelsPerFrame) {
            delta = plan.clampedDelta(delta + snap.delta)
            snapFrame = snap.target.frame
        }
        var move = MoveDrag(plan: plan, start: .zero, startRow: row, snapper: snapper, duplicate: false, insert: false)
        move.delta = delta
        move.trackOffset = plan.clampedTrackOffset(trackOffset, project: project)
        drag = .move(move)
        markDirty(.all)
    }

    /// Starts a trim of one edge by `deltaFrames` and leaves it in progress (scripting).
    func stageTrim(clip id: String, edge: TrimEdge, deltaFrames: Int, ripple: Bool = false) {
        let project = session.project
        guard let clip = project.clip(id), let limits = TimelineGestures.trimLimits(project: project, clip: id, edge: edge, ripple: ripple) else { return }
        let group = Set(project.linkedClips(of: id))
        session.selection = EditorSelection(clips: group)
        let snapper = Snapper(project: project, playhead: session.playhead, excluding: group)
        let original = edge == .head ? clip.start : clip.end
        var frame = original + deltaFrames
        snapFrame = nil
        if session.snapping, let snap = snapper.snap(Double(frame), threshold: Double(Snapper.threshold) / scale.pixelsPerFrame) {
            frame = snap.frame
            snapFrame = snap.frame
        }
        frame = min(max(frame, limits.lowerBound), limits.upperBound)
        drag = .trim(TrimDrag(clip: id, edge: edge, ripple: ripple, start: .zero, original: original, toFrame: frame, limits: limits,
                              snapper: snapper, group: group))
        ripplePreview = nil
        markDirty(.all)
    }
}

// MARK: - Performance sweep

/// A scripted scroll-and-zoom sweep driven at the display's rate, logging
/// each frame's time and the main thread's work, then a summary.
@MainActor
final class TimelineSweep: NSObject {
    private weak var timeline: TimelineView?
    private let logPath: String?
    private var link: CADisplayLink?
    private var timer: Timer?
    private var frame = 0
    private var lastTimestamp: CFTimeInterval?
    private var intervals: [Double] = []
    private var works: [Double] = []
    private var phaseWorks: [String: [Double]] = [:]
    private let watchdog = TimelineStallWatchdog()
    private var startFit = 0.0
    private var tickedByLink = false
    private var phaseStarts: [(time: Double, name: String)] = []

    /// Phases, each this many frames at 120 Hz (2 s).
    private static let phaseFrames = 240
    private static let phases = ["pan-fit", "zoom-in", "pan-close", "zoom-out", "pan-medium", "vertical"]

    init(timeline: TimelineView, logPath: String?) {
        self.timeline = timeline
        self.logPath = logPath
    }

    func start() {
        guard let timeline else { return }
        if let logPath { try? "".write(toFile: logPath, atomically: true, encoding: .utf8) }
        timeline.zoomToFit()
        timeline.flush()
        startFit = timeline.scale.pixelsPerFrame
        TimelineHarness.log("sweep start: \(TimelineHarness.orderedClips(timeline.session.project).count) clips, fit \(String(format: "%.4f", startFit)) px/frame, view \(Int(timeline.clipAreaSize.width))×\(Int(timeline.clipAreaSize.height))")
        watchdog.start()
        timeline.onRender = { [weak self] duration in
            let count = TimelineClipLayer.configureCount
            TimelineClipLayer.configureCount = 0
            guard let self, duration > 0.008 else { return }
            TimelineHarness.log(String(format: "slow render %.1f ms at frame %d (%d clips re-laid out, %d layers)", duration * 1000, self.frame, count,
                                       self.timeline?.clipArea.activeClips.count ?? 0))
        }
        let link = timeline.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        // A window behind others may get no display-link callbacks: fall back to a 120 Hz timer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.tickedByLink, self.link != nil else { return }
            TimelineHarness.log("display link idle (occluded window): driving with a 120 Hz timer")
            self.link?.invalidate()
            self.link = nil
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.step(timestamp: CACurrentMediaTime()) }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        tickedByLink = true
        step(timestamp: link.timestamp)
    }

    private func step(timestamp: CFTimeInterval) {
        guard let timeline else { return }
        if let last = lastTimestamp { intervals.append((timestamp - last) * 1000) }
        lastTimestamp = timestamp
        let phaseIndex = frame / Self.phaseFrames
        guard phaseIndex < Self.phases.count else { finish(); return }
        let phase = Self.phases[phaseIndex]
        if phaseStarts.last?.name != phase { phaseStarts.append((CACurrentMediaTime(), phase)) }
        let t = Double(frame % Self.phaseFrames) / Double(Self.phaseFrames)
        let width = Double(timeline.clipAreaSize.width)
        let started = CACurrentMediaTime()
        switch phase {
        case "pan-fit", "pan-close", "pan-medium":
            // The medium pan runs at 40 points a second of programme.
            if phase == "pan-medium", frame % Self.phaseFrames == 0 { timeline.pixelsPerSecond = 40 }
            // A trackpad pan: 1800 points a second, back and forth.
            let direction = t < 0.5 ? 1.0 : -1.0
            timeline.scale.originFrame += direction * 15 / timeline.scale.pixelsPerFrame
            timeline.clampScroll()
        case "zoom-in":
            // From the whole project to frame level, around the middle.
            let target = TimelineZoom.maxPixelsPerFrame
            let factor = pow(target / startFit, 1.0 / Double(Self.phaseFrames))
            timeline.zoom(by: factor, aroundX: width / 2)
        case "zoom-out":
            let factor = pow(startFit / TimelineZoom.maxPixelsPerFrame, 1.0 / Double(Self.phaseFrames))
            timeline.zoom(by: factor, aroundX: width * 0.4)
        case "vertical":
            timeline.scrollY += CGFloat(t < 0.5 ? 6 : -6)
            timeline.clampScroll()
        default:
            break
        }
        timeline.flush()
        CATransaction.flush()
        let work = (CACurrentMediaTime() - started) * 1000
        works.append(work)
        phaseWorks[phase, default: []].append(work)
        if frame % 10 == 0 {
            TimelineHarness.log(String(format: "frame %d %@ work=%.2fms interval=%.2fms ppf=%.4f layers=%d", frame, phase, work,
                                       intervals.last ?? 0, timeline.scale.pixelsPerFrame, timeline.clipArea.activeClips.count))
        }
        frame += 1
    }

    /// Called once the sweep has logged its summary.
    var onFinish: (() -> Void)?

    private func finish() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        let stalls = watchdog.stop()
        func stats(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "n/a" }
            let sorted = values.sorted()
            func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
            return String(format: "p50 %.2f ms, p95 %.2f ms, max %.2f ms", pct(0.5), pct(0.95), sorted.last!)
        }
        var lines = ["sweep done: \(works.count) frames"]
        lines.append("frame interval: \(stats(intervals))")
        lines.append("main-thread work per frame (layout + commit): \(stats(works))")
        for phase in Self.phases { lines.append("  \(phase): \(stats(phaseWorks[phase] ?? []))") }
        lines.append("main-thread stalls > 8 ms (watchdog): \(stalls.count)\(stalls.isEmpty ? "" : String(format: ", max %.1f ms", stalls.map(\.delay).max()!))")
        for stall in stalls {
            let phase = phaseStarts.last { $0.time <= stall.time }?.name ?? "before"
            lines.append(String(format: "  stall %.1f ms in %@", stall.delay, phase))
        }
        lines.append("frames with work > 8 ms: \(works.filter { $0 > 8 }.count)")
        for line in lines {
            TimelineHarness.log(line)
            print(line)
        }
        timeline?.onRender = nil
        onFinish?()
        onFinish = nil
    }
}

/// Measures how late the main queue runs a block posted every 2 ms from
/// another thread: a delay over 8 ms is a main-thread stall.
final class TimelineStallWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var stalls: [(time: Double, delay: Double)] = []
    private var thread: Thread?

    func start() {
        lock.lock(); running = true; stalls = []; lock.unlock()
        let thread = Thread { [weak self] in
            while let self, self.isRunning {
                let posted = CACurrentMediaTime()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    let delay = (CACurrentMediaTime() - posted) * 1000
                    if delay > 8 { self.record(posted, delay) }
                    done.signal()
                }
                done.wait()
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        self.thread = thread
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    private func record(_ time: Double, _ delay: Double) { lock.lock(); stalls.append((time, delay)); lock.unlock() }

    func stop() -> [(time: Double, delay: Double)] {
        lock.lock(); running = false; let result = stalls; lock.unlock()
        return result
    }
}

// MARK: - Fixtures

/// Generated media and an N-clip, multi-track project over it, for
/// performance runs and snapshots (`--timeline-fixture N`).
enum TimelineFixture {
    static let movieSeconds = 12.0
    static let colors: [(CGFloat, CGFloat, CGFloat)] = [(0.85, 0.32, 0.25), (0.25, 0.55, 0.85), (0.3, 0.7, 0.4), (0.85, 0.65, 0.2),
                                                        (0.6, 0.35, 0.75), (0.2, 0.65, 0.7)]

    /// Media under a per-user temporary folder, generated once.
    static func media() async throws -> [MediaRef] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-timeline-fixture-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var refs: [MediaRef] = []
        for (index, color) in colors.enumerated() {
            let url = folder.appendingPathComponent(String(format: "Shot %02d.mov", index + 1))
            if !FileManager.default.fileExists(atPath: url.path) {
                try await writeMovie(url, index: index, color: color)
            }
            var ref = try await MediaLibrary.probe(url)
            ref.id = "media-\(index)"
            refs.append(ref)
        }
        let music = folder.appendingPathComponent("Music Bed.wav")
        if !FileManager.default.fileExists(atPath: music.path) { try writeMusic(music, seconds: 40) }
        var musicRef = try await MediaLibrary.probe(music)
        musicRef.id = "media-music"
        refs.append(musicRef)
        refs.append(MediaRef(id: "media-offline", path: "/nonexistent/Missing Interview.mov", kind: .video, duration: 20,
                             size: PixelSize(width: 1920, height: 1080), fps: 30))
        return refs
    }

    /// About `count` clips: picture with linked sound on V1/A1, overlays on
    /// V2, music on A2, with gaps, dissolves, fades, a disabled clip and an offline one.
    static func project(clips count: Int) async throws -> Project {
        let media = try await media()
        let videos = Array(media.prefix(colors.count))
        let music = media.first { $0.id == "media-music" }!
        var project = Project(settings: Settings(width: 1920, height: 1080, fps: .fps30), media: media,
                              videoTracks: [Track(id: "V1", name: "V1"), Track(id: "V2", name: "V2"), Track(id: "V3", name: "V3")],
                              audioTracks: [Track(id: "A1", name: "A1"), Track(id: "A2", name: "A2"), Track(id: "A3", name: "A3")])
        let fps = project.settings.fps
        let mediaFrames = fps.frame(atSeconds: movieSeconds)
        let pairs = max(1, Int(Double(count) * 0.3))
        let overlays = max(1, Int(Double(count) * 0.25))
        let beds = max(1, count - 2 * pairs - overlays)
        let durations = [75, 120, 54, 96, 150, 66, 110, 84, 135, 60]
        var frame = 0
        for i in 0..<pairs {
            if i > 0, i % 7 == 0 { frame += 30 }
            let duration = durations[i % durations.count]
            let sourceIn = 30 + (i * 37) % max(1, mediaFrames - duration - 60)
            let source = videos[i % videos.count]
            let link = "link-\(i)"
            var video = Clip(id: "v1-\(i)", mediaID: source.id, start: frame, duration: duration, sourceIn: RationalTime(fps.time(ofFrame: sourceIn)), linkID: link)
            var audio = Clip(id: "a1-\(i)", mediaID: source.id, start: frame, duration: duration, sourceIn: RationalTime(fps.time(ofFrame: sourceIn)), linkID: link)
            if i == 0 { video.fadeIn = 20; audio.fadeIn = 20 }
            if i == 5 { video.enabled = false }
            project.videoTracks[0].clips.append(video)
            project.audioTracks[0].clips.append(audio)
            frame += duration
        }
        // Dissolves on every third cut of V1.
        let v1 = project.videoTracks[0].clips
        for i in 1..<max(1, v1.count) where i % 3 == 1 && v1[i - 1].end == v1[i].start {
            project.videoTracks[0].transitions.append(Transition(id: "x-\(i)", kind: i % 2 == 1 ? .crossDissolve : .dipToBlack, duration: 20,
                                                                 leftClip: v1[i - 1].id, rightClip: v1[i].id))
        }
        let total = max(frame, 300)
        // Overlays on V2, spread over the programme.
        let spacing = max(60, total / overlays)
        for i in 0..<overlays {
            let start = i * spacing + 20
            let duration = min(spacing - 10, [60, 90, 45, 75][i % 4])
            guard duration > 0 else { continue }
            let offline = i == 2
            var clip = Clip(id: "v2-\(i)", mediaID: offline ? "media-offline" : videos[(i + 2) % videos.count].id, start: start, duration: duration,
                            sourceIn: RationalTime(fps.time(ofFrame: 15)))
            if i % 3 == 0 { clip.fadeIn = 12; clip.fadeOut = 12 }
            if i % 4 == 1 { clip.opacity = 0.7; clip.scale = 0.5; clip.position = Offset(x: 0.25, y: -0.25) }
            project.videoTracks[1].clips.append(clip)
        }
        // Music beds on A2.
        let bedSpacing = max(60, total / beds)
        let musicFrames = fps.frame(atSeconds: music.duration)
        for i in 0..<beds {
            let start = i * bedSpacing
            let duration = min(bedSpacing - 6, musicFrames - 30)
            guard duration > 0 else { continue }
            var clip = Clip(id: "a2-\(i)", mediaID: music.id, start: start, duration: duration, sourceIn: RationalTime(fps.time(ofFrame: (i * 90) % max(1, musicFrames - duration))))
            clip.volume = -6
            clip.fadeIn = min(30, duration / 4)
            clip.fadeOut = min(45, duration / 4)
            project.audioTracks[1].clips.append(clip)
        }
        return project
    }

    private static func writeMovie(_ url: URL, index: Int, color: (CGFloat, CGFloat, CGFloat)) async throws {
        let width = 320, height = 180, fps: Int32 = 30
        let frames = Int(movieSeconds * Double(fps))
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(video)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        audio.expectsMediaDataInRealTime = false
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let totalSamples = Int(movieSeconds * 48_000)
        var frame = 0, sample = 0
        while frame < frames || sample < totalSamples {
            var progressed = false
            if frame < frames, video.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw CocoaError(.fileWriteUnknown) }
                drawFrame(buffer, frame: frame, index: index, color: color, width: width, height: height)
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else { throw writer.error! }
                frame += 1
                if frame == frames { video.markAsFinished() }
                progressed = true
            }
            if sample < totalSamples, audio.isReadyForMoreMediaData {
                let count = min(4800, totalSamples - sample)
                guard audio.append(try audioBuffer(from: sample, count: count, voice: index)) else { throw writer.error! }
                sample += count
                if sample == totalSamples { audio.markAsFinished() }
                progressed = true
            }
            if !progressed { try await Task.sleep(for: .milliseconds(2)) }
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func drawFrame(_ buffer: CVPixelBuffer, frame: Int, index: Int, color: (CGFloat, CGFloat, CGFloat), width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        // A sky-to-ground gradient in the shot's colour, a sun that moves, and the shot and frame number.
        let t = CGFloat(frame) / CGFloat(movieSeconds * 30)
        let top = CGColor(srgbRed: color.0 * 0.55 + 0.25, green: color.1 * 0.55 + 0.25, blue: color.2 * 0.55 + 0.3, alpha: 1)
        let bottom = CGColor(srgbRed: color.0 * 0.6, green: color.1 * 0.6, blue: color.2 * 0.6, alpha: 1)
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [bottom, top] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: height), options: [])
        context.setFillColor(CGColor(srgbRed: 1, green: 0.95, blue: 0.8, alpha: 0.9))
        context.fillEllipse(in: CGRect(x: 20 + t * CGFloat(width - 80), y: CGFloat(height) * 0.55, width: 36, height: 36))
        context.setFillColor(CGColor(gray: 0, alpha: 0.35))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 4))
        let text = String(format: "%d · %03d", index + 1, frame)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 30, nil)
        let attributed = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font,
                                                                       .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 0.95)])
        let line = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: 14, y: 12)
        CTLineDraw(line, context)
    }

    /// Speech-like bursts: a voiced tone under a syllable envelope.
    private static func samples(from start: Int, count: Int, voice: Int) -> [Int16] {
        var result = [Int16](repeating: 0, count: count * 2)
        let pitch = 140.0 + Double(voice) * 25
        for i in 0..<count {
            let t = Double(start + i) / 48_000
            let syllable = max(0, sin(2 * .pi * (2.6 + Double(voice) * 0.2) * t))
            let phrase = max(0, sin(2 * .pi * 0.31 * t + Double(voice)))
            let envelope = pow(syllable, 1.5) * (0.25 + 0.75 * phrase)
            let value = envelope * (0.55 * sin(2 * .pi * pitch * t) + 0.25 * sin(2 * .pi * pitch * 2.02 * t) + 0.12 * sin(2 * .pi * pitch * 3.1 * t))
            let sample = Int16(max(-1, min(1, value)) * 30_000)
            result[i * 2] = sample
            result[i * 2 + 1] = sample
        }
        return result
    }

    private static func audioBuffer(from start: Int, count: Int, voice: Int) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                                      mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                                      mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        let data = samples(from: start, count: count, voice: voice)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count * 2, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: data.count * 2, flags: 0, blockBufferOut: &block)
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: $0.count) }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: count,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000),
                                                             packetDescriptions: nil, sampleBufferOut: &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        return buffer
    }

    /// A music bed: chords with a beat, so the waveform has shape.
    private static func writeMusic(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let count = Int(seconds * 48_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        let out = buffer.int16ChannelData![0]
        let chords: [[Double]] = [[220, 277.2, 329.6], [196, 246.9, 293.7], [174.6, 220, 261.6], [196, 246.9, 311.1]]
        for i in 0..<count {
            let t = Double(i) / 48_000
            let chord = chords[Int(t / 2) % chords.count]
            let beat = exp(-8 * (t.truncatingRemainder(dividingBy: 0.5)))
            let swell = 0.55 + 0.45 * sin(2 * .pi * t / 9)
            var value = chord.reduce(0) { $0 + sin(2 * .pi * $1 * t) } / 3 * 0.45 * swell
            value += beat * 0.4 * sin(2 * .pi * 60 * t)
            let sample = Int16(max(-1, min(1, value)) * 30_000)
            out[i * 2] = sample
            out[i * 2 + 1] = sample
        }
        try file.write(from: buffer)
    }
}
