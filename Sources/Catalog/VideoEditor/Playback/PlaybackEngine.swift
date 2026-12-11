import AVFoundation
import AppKit
import QuartzCore

/// The editor's transport: plays, shuttles, seeks and scrubs the session's
/// composition, and puts its frames in `layer`.
///
/// - **Two players, A and B.** After an edit the composition is rebuilt
///   (coalesced: one rebuild per run-loop turn, and none while a swap is
///   under way) and loaded into the idle player. Paused, it seeks there and
///   takes over the moment its frame is decoded; playing, it prerolls a
///   moment ahead and both players switch at the same host time
///   (`setRate(_:time:atHostTime:)`), so the picture and sound never stop.
///   An edit that leaves the composition's structure alone (opacity, crop,
///   transform, volume, fades, render size) just swaps the item's video
///   composition and audio mix in place.
/// - **No flash:** frames reach the screen through `AVPlayerItemVideoOutput`
///   and `FrameRenderer`, which holds the last frame until a new one exists.
/// - **Scrubbing** chases (`FrameChaser`): one seek in flight, always to the
///   newest target; exact when the pointer is slow, a small tolerance while
///   it's fast, exact again when it settles.
/// - **Shuttle:** forward 1× and 2× play natively with the player's sound;
///   faster or reverse use the player's rate when the item allows it (muted,
///   with scrub audio), else stepping by host time.
/// - **Past the composition's end** (hidden, disabled or offline clips at
///   the end of the timeline): black, with the clock running on host time
///   to the project's end, where playback stops (or loops).
@MainActor
final class PlaybackEngine: NSObject, EditorTransport {
    let session: EditorSession
    /// The picture; its contents are the latest frame's IOSurface.
    let layer = CALayer()
    let renderer: FrameRenderer
    let scrubAudio: ScrubAudioEngine
    /// Play state, rate or the composition changed (for the transport bar).
    var onStateChange: (() -> Void)?
    /// Playback runs past the end back to the start.
    var loops: Bool {
        get { AppState.defaults.bool(forKey: "videoEditorLoop") }
        set { AppState.defaults.set(newValue, forKey: "videoEditorLoop"); onStateChange?() }
    }

    private(set) var rate: Double = 0
    var isPlaying: Bool { rate != 0 }
    /// What's playing now, and its structure (what an in-place update must match).
    private(set) var built: BuiltComposition?
    private var structure: Structure?
    /// The first frame past the composition: black from here to the project's end.
    private(set) var compositionEndFrame = 0
    var projectEndFrame: Int { session.project.duration }

    private enum Mode { case paused, native, emulated, blackTail }
    private var mode = Mode.paused
    private var generation = 0
    private let lanes = [Lane(index: 0), Lane(index: 1)]
    private var activeIndex = 0
    private var active: Lane { lanes[activeIndex] }
    private var standby: Lane { lanes[1 - activeIndex] }
    private var chaser: FrameChaser!

    // Rebuilds and swaps.
    private struct Swap {
        let lane: Int
        let built: BuiltComposition
        let structure: Structure
        let token: Int
        let playing: Bool
    }
    private var swap: Swap?
    private var swapToken = 0
    private var rebuildScheduled = false
    private var rebuildNeeded = false
    /// When the oldest edit not yet on screen happened.
    private var changeTime: Double?
    private var fastSwapPending: (time: Double, playing: Bool)?
    private var swapLead = 0.08
    private var fastRefreshToken = 0

    // Scrubbing.
    private var scrubbing = false
    private var lastScrubFrame: Int?
    private var resumeRate: Double = 0
    private var velocity = ScrubVelocity()
    private var settleTimer: Timer?
    private var scrubSequence = 0
    private var scrubRequests: [(sequence: Int, time: Double, frame: Int)] = []
    private var landedSequence: Int?
    /// The last frame the renderer put on screen, and when.
    private var lastShown: (frame: Int?, host: Double)?
    private var seekIssued = 0.0
    private var seekToken = 0
    private var awaitingSeek: (target: FrameChaser.Target, token: Int, done: () -> Void)?
    private var blackRequest: Int?

    // Playhead bookkeeping.
    private var lastWrittenPlayhead: Int?
    private var lastTarget = 0

    // Scrub audio sources.
    private var scrubPCM: [String: ScrubAudio] = [:]
    private var scrubPCMPaths: [String: String] = [:]
    private var scrubLoads: [String: Task<Void, Never>] = [:]
    private var scrubMix = ScrubMix.empty

    private let watchdog = MainThreadWatchdog()
    private var activity: NSObjectProtocol?
    private var tornDown = false

    init(session: EditorSession) {
        self.session = session
        layer.backgroundColor = NSColor.black.cgColor
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        renderer = FrameRenderer(layer: layer)
        scrubAudio = ScrubAudioEngine(sampleRate: session.project.settings.sampleRate)
        super.init()
        chaser = FrameChaser { [weak self] target, done in self?.performSeek(target, done: done) ?? done() }
        chaser.onLanded = { [weak self] target in
            guard let self, EditorLog.shared.isEnabled else { return }
            EditorLog.shared.log("seek", "frame=\(target.frame) exact=\(target.exact ? 1 : 0) ms=\(EditorLog.ms(EditorLog.now - self.seekIssued))")
        }
        renderer.onReport = { [weak self] report in self?.handle(report) }
        renderer.onShuttleAudio = { [weak scrubAudio] seconds, rate in scrubAudio?.scrub(toSeconds: seconds, rate: rate) }
        session.transport = self
        lastWrittenPlayhead = session.playhead
        observeSession()
        rebuild()
    }

    /// Starts frame delivery for the view showing `layer` (its display's refresh rate).
    func attach(to view: NSView) {
        renderer.start(for: view)
        renderer.wake()
    }

    /// Stops everything for good: the window is closing.
    func tearDown() {
        guard !tornDown else { return }
        pause()
        tornDown = true
        settleTimer?.invalidate()
        renderer.stop()
        for lane in lanes { lane.clear() }
        scrubAudio.tearDown()
        for task in scrubLoads.values { task.cancel() }
        scrubLoads.removeAll()
        watchdog.stop()
        endActivity()
        if session.transport === self { session.transport = nil }
        onStateChange = nil
    }

    // MARK: Observing the session

    private func observeSession() {
        withObservationTracking {
            _ = session.project
            _ = session.mediaGeneration
            _ = session.playhead
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.tornDown else { return }
                    self.sessionChanged()
                    self.observeSession()
                }
            }
        }
    }

    private var observedProject: Project?
    private var observedGeneration = -1

    private func sessionChanged() {
        if session.project != observedProject || session.mediaGeneration != observedGeneration {
            changeTime = changeTime ?? EditorLog.now
            scheduleRebuild()
        }
        // The playhead moved by someone else (a paste, the assistant): show it.
        if session.playhead != lastWrittenPlayhead, !scrubbing {
            seek(toFrame: session.playhead)
        }
    }

    private func scheduleRebuild() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.tornDown else { return }
                self.rebuildScheduled = false
                self.rebuild()
            }
        }
    }

    // MARK: Rebuilding

    /// The structure an in-place update must share: the project without the
    /// clip properties that only the video composition and audio mix carry.
    struct Structure: Equatable {
        let project: Project
        let loaded: Set<String>

        init(_ built: BuiltComposition) {
            var project = built.project
            project.settings.width = 0
            project.settings.height = 0
            for address in project.trackAddresses {
                for index in project[track: address].clips.indices {
                    var clip = project[track: address].clips[index]
                    clip.volume = 0; clip.fadeIn = 0; clip.fadeOut = 0; clip.opacity = 1
                    clip.crop = .none; clip.position = .zero; clip.scale = 1; clip.rotation = 0
                    project[track: address].clips[index] = clip
                }
            }
            self.project = project
            loaded = Set(built.media.keys)
        }
    }

    private func rebuild() {
        guard !tornDown else { return }
        if swap != nil || scrubbing { rebuildNeeded = true; return }
        rebuildNeeded = false
        observedProject = session.project
        observedGeneration = session.mediaGeneration
        let started = EditorLog.now
        let new = session.composition
        EditorLog.shared.log("build", "ms=\(EditorLog.ms(EditorLog.now - started)) clips=\(new.segments.count)")
        let fps = new.project.settings.fps
        updateScrubMix(new.project)
        compositionEndFrame = new.duration > .zero ? fps.frame(at: new.duration) : 0
        renderer.configure(fps: fps, compositionEnd: new.duration, projectEnd: new.project.duration)
        let key = Structure(new)

        if new.duration <= .zero {
            // Nothing composed: an empty timeline, or every clip offline.
            for lane in lanes { lane.clear() }
            built = new
            structure = key
            renderer.setClock(.stopped, shuttleAudio: false)
            renderer.setSource(.black)
            if isPlaying, mode != .blackTail { enterBlackTail(at: session.playhead, host: EditorLog.now) }
            logSwap(kind: "empty")
            onStateChange?()
            return
        }

        if let current = built, structure == key, let item = active.item, current.duration == new.duration {
            // Same structure: swap the video composition and mix in place.
            item.videoComposition = new.videoComposition
            item.audioMix = new.audioMix
            active.built = new
            built = new
            structure = key
            if let changeTime { fastSwapPending = (changeTime, isPlaying) }
            self.changeTime = nil
            if !isPlaying, mode != .blackTail {
                // The player redraws the paused frame with the new composition by itself;
                // if it hasn't within a couple of frames, decode it again.
                renderer.hurry(for: 0.1)
                fastRefreshToken += 1
                let token = fastRefreshToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.fastRefreshToken == token, self.fastSwapPending != nil, !self.isPlaying else { return }
                        self.refreshFrame()
                    }
                }
            }
            onStateChange?()
            return
        }

        swapToken += 1
        let lane = standby
        let playing = isPlaying && mode == .native && rate > 0
        swap = Swap(lane: lane.index, built: new, structure: key, token: swapToken, playing: playing)
        let token = swapToken
        if playing {
            lane.load(new) { [weak self] in self?.swapReady(token) }
            return
        }
        // Paused: seek the new item as it loads, and switch to it the
        // moment its output has the frame (the old frame holds meanwhile).
        let frame = session.playhead
        guard frame < fps.frame(at: new.duration) else {
            lane.load(new, seekTo: nil) { }
            finishSwap(token, host: EditorLog.now)
            renderer.setSource(.black)
            return
        }
        let time = fps.time(ofFrame: frame)
        lane.load(new, seekTo: time) { }
        if let output = lane.output {
            renderer.promote(.init(output: output, lane: lane.index, cue: .frame(time), token: token))
            renderer.hurry(for: 0.5)
        }
    }

    /// Playing: the idle player has the new item, ready to preroll.
    private func swapReady(_ token: Int) {
        guard let swap, swap.token == token else { return }
        let lane = lanes[swap.lane]
        guard isPlaying, mode == .native, rate > 0 else {
            // Playback stopped meanwhile: start over, paused.
            cancelSwap()
            scheduleRebuild()
            return
        }
        playingSwap(token, lane: lane)
    }

    /// Playing: preroll the new item a moment ahead, then switch both
    /// players at the same host time so sound and picture carry on.
    private func playingSwap(_ token: Int, lane: Lane) {
        guard let output = lane.output, let activeOutput = active.output else { cancelSwap(); return }
        let rate = self.rate
        let now = EditorLog.now
        let started = now
        let activeTime = activeOutput.itemTime(forHostTime: now).seconds
        let ahead = activeTime + swapLead * rate
        guard let swap, ahead < swap.built.duration.seconds - 0.1 else {
            // Too near the end to switch smoothly: switch at once.
            cancelSwap()
            pause()
            return
        }
        let fps = swap.built.project.settings.fps
        let target = fps.time(ofFrame: fps.nearestFrame(toSeconds: ahead))
        lane.player.isMuted = !(rate == 1 || rate == 2)
        lane.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.swap?.token == token else { return }
                    lane.player.preroll(atRate: Float(rate)) { [weak self] _ in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.swap?.token == token, self.isPlaying, self.rate == rate,
                                      let activeOutput = self.active.output else { return }
                                let now = EditorLog.now
                                let activeNow = activeOutput.itemTime(forHostTime: now).seconds
                                let at = now + (target.seconds - activeNow) / rate
                                let prepared = now - started
                                EditorLog.shared.log("swapstep", "prerolled=\(EditorLog.ms(prepared)) spare=\(EditorLog.ms(at - now))")
                                guard at - now > 0.008 else {
                                    // Prerolling took longer than the lead: try again further ahead.
                                    self.swapLead = min(1.0, max(self.swapLead * 2, prepared * 2))
                                    self.playingSwap(token, lane: lane)
                                    return
                                }
                                // Lead next time by what this took, with room to spare.
                                self.swapLead = min(1.0, max(0.08, prepared * 1.5 + 0.03))
                                let host = CMTime(seconds: at, preferredTimescale: 1_000_000_000)
                                lane.player.setRate(Float(rate), time: target, atHostTime: host)
                                self.active.player.setRate(0, time: .invalid, atHostTime: host)
                                self.renderer.promote(.init(output: output, lane: lane.index, cue: .host(at), token: token))
                            }
                        }
                    }
                }
            }
        }
    }

    private func finishSwap(_ token: Int, host: Double) {
        guard let swap, swap.token == token else { return }
        let old = active
        activeIndex = swap.lane
        built = swap.built
        structure = swap.structure
        self.swap = nil
        old.clear()
        logSwap(kind: swap.playing ? "playing" : "item", shown: host)
        if mode == .native, let output = active.output {
            renderer.setClock(.player(output, rate: rate, generation: generation), shuttleAudio: !(rate == 1 || rate == 2))
        }
        onStateChange?()
        if rebuildNeeded { scheduleRebuild() }
    }

    private func cancelSwap() {
        guard let swap else { return }
        self.swap = nil
        renderer.promote(nil)
        lanes[swap.lane].clear()
        rebuildNeeded = true
    }

    private func logSwap(kind: String, shown: Double? = nil) {
        guard let changed = changeTime else { return }
        changeTime = nil
        let at = renderer.nextVsync(after: shown ?? EditorLog.now)
        EditorLog.shared.log("swap", "kind=\(kind) latency=\(EditorLog.ms(at - changed))")
    }

    /// Paused after an in-place update: decode the current frame again.
    private func refreshFrame() {
        let frame = session.playhead
        if frame >= compositionEndFrame { renderer.setSource(.black); logSwap(kind: "fast"); return }
        showOutput()
        scrubSequence += 1
        chaser.chase(.init(frame: frame, tolerance: .zero, sequence: scrubSequence), force: true)
    }

    // MARK: Reports from the render thread

    private func handle(_ report: FrameRenderer.Report) {
        guard !tornDown else { return }
        if let promoted = report.promoted { finishSwap(promoted.token, host: promoted.host) }
        if let frame = report.frame, frame.generation == generation, isPlaying {
            write(playhead: frame.value)
            if mode == .emulated { chaseShuttle(frame.value) }
        }
        if let shown = report.shown {
            let at = renderer.nextVsync(after: shown.host)
            let fps = built?.project.settings.fps ?? session.project.settings.fps
            lastShown = (shown.itemTime.flatMap { $0.isNumeric ? fps.nearestFrame(toSeconds: $0.seconds) : nil }, shown.host)
            if let awaiting = awaitingSeek, matches(lastShown?.frame, awaiting.target) { finishSeek(shown: shown.host) }
            if let landed = landedSequence {
                landedSequence = nil
                serveScrubRequests(upTo: landed, shown: at)
                servedFast(at: at)
            } else if let pending = fastSwapPending, !pending.playing, shown.itemTime != nil, shown.host > pending.time {
                servedFast(at: at)
            } else if let pending = fastSwapPending, pending.playing {
                fastSwapPending = nil
                EditorLog.shared.log("swap", "kind=fast latency=\(EditorLog.ms(at - pending.time))")
            }
            if shown.itemTime == nil, let black = blackRequest {
                blackRequest = nil
                serveScrubRequests(upTo: black, shown: at)
            }
        }
        if let boundary = report.boundary, boundary.generation == generation { reachedBoundary(host: boundary.host) }
    }

    /// An in-place update's frame reached the screen.
    private func servedFast(at shown: Double) {
        guard let pending = fastSwapPending, !pending.playing else { return }
        fastSwapPending = nil
        EditorLog.shared.log("swap", "kind=fast latency=\(EditorLog.ms(shown - pending.time))")
    }

    private func write(playhead frame: Int) {
        lastWrittenPlayhead = frame
        if session.playhead != frame { session.playhead = frame }
    }

    // MARK: Transport

    func play() {
        guard !tornDown else { return }
        if projectEndFrame == 0 { NSSound.beep(); return }
        setRate(1)
    }

    func pause() {
        guard isPlaying || mode != .paused else { return }
        stopClock()
        onStateChange?()
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func shuttle(direction: Int) {
        guard projectEndFrame > 0 else { NSSound.beep(); return }
        let next: Double
        if direction > 0 {
            next = rate <= 0 ? 1 : min(8, rate * 2)
        } else {
            next = rate >= 0 ? -1 : max(-8, rate * 2)
        }
        setRate(next)
    }

    func seek(toFrame frame: Int) {
        let frame = max(0, min(frame, projectEndFrame))
        write(playhead: frame)
        if isPlaying {
            let rate = self.rate
            stopClock(keepActivity: true)
            show(frame: frame, tolerance: .zero)
            setRate(rate)
        } else {
            show(frame: frame, tolerance: .zero)
        }
    }

    func step(frames: Int) {
        if isPlaying { pause() }
        seek(toFrame: session.playhead + frames)
    }

    func beginScrub() {
        guard !scrubbing else { return }
        resumeRate = rate
        if isPlaying { stopClock(keepActivity: true) }
        scrubbing = true
        lastScrubFrame = nil
        velocity.reset()
        scrubRequests.removeAll()
        scrubAudio.warmUp()
        watchdog.start()
        beginActivity()
    }

    func scrub(toFrame frame: Int) {
        if !scrubbing { beginScrub() }
        let frame = max(0, min(frame, projectEndFrame))
        let now = EditorLog.now
        velocity.add(frame: Double(frame), at: now)
        guard frame != lastScrubFrame else { return }
        lastScrubFrame = frame
        write(playhead: frame)
        let fps = session.project.settings.fps
        let speed = velocity.speed(at: now)
        scrubSequence += 1
        if EditorLog.shared.isEnabled { scrubRequests.append((scrubSequence, now, frame)) }
        show(frame: frame, tolerance: FrameChaser.tolerance(speed: speed, fps: fps), sequence: scrubSequence)
        scrubAudio.scrub(toSeconds: fps.seconds(ofFrame: frame), rate: speed / fps.framesPerSecond, requestTime: now)
        // When the pointer rests, the frame under it becomes exact.
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.scrubbing else { return }
                self.settle()
            }
        }
    }

    func endScrub() {
        guard scrubbing else { return }
        settleTimer?.invalidate()
        settle()
        scrubbing = false
        scrubAudio.silence()
        watchdog.stop()
        if resumeRate != 0 { setRate(resumeRate) } else { endActivity() }
        resumeRate = 0
        if rebuildNeeded { scheduleRebuild() }
    }

    private func settle() {
        guard let target = chaser.target, !target.exact else { return }
        scrubSequence += 1
        chaser.chase(.init(frame: session.playhead, tolerance: .zero, sequence: scrubSequence))
    }

    // MARK: Showing frames

    private func showOutput() {
        if let output = active.output, renderer.currentSourceLane != active.index || swap == nil {
            renderer.setSource(.output(output, lane: active.index))
        }
    }

    /// Puts `frame` on screen: black past the composition, else a chase seek.
    private func show(frame: Int, tolerance: CMTime, sequence: Int? = nil) {
        if swap != nil, !isPlaying { cancelSwap(); scheduleRebuild() }
        let sequence = sequence ?? { scrubSequence += 1; return scrubSequence }()
        lastTarget = frame
        if frame >= compositionEndFrame || active.item == nil {
            chaser.reset()
            renderer.setSource(.black)
            blackRequest = sequence
            renderer.wake(for: 0.2)
            return
        }
        showOutput()
        chaser.chase(.init(frame: frame, tolerance: tolerance, sequence: sequence))
    }

    /// Seeks the active player. The chaser's next target waits until this
    /// one's frame is on screen (a seek reports back before its frame is
    /// decoded, and seeking again then would throw the decode away).
    private func performSeek(_ target: FrameChaser.Target, done: @escaping () -> Void) {
        guard let item = active.item, let built else { done(); return }
        let fps = built.project.settings.fps
        let time = CMTimeMinimum(fps.time(ofFrame: target.frame), CMTimeSubtract(item.duration.isNumeric ? item.duration : built.duration, CMTime(value: 1, timescale: 1000)))
        renderer.hurry()
        seekIssued = EditorLog.now
        seekToken += 1
        let token = seekToken
        awaitingSeek = (target, token, done)
        active.player.seek(to: time, toleranceBefore: target.tolerance, toleranceAfter: target.tolerance) { finished in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, let awaiting = self.awaitingSeek, awaiting.token == token else { return }
                    if !finished { self.finishSeek(shown: nil); return }
                    if let shown = self.lastShown, self.matches(shown.frame, awaiting.target) {
                        // On screen already (decoded before the seek reported, or it was showing).
                        self.finishSeek(shown: max(shown.host, self.seekIssued))
                        return
                    }
                    self.renderer.pullNow()
                    self.renderer.wake(for: 0.5)
                    // A frame that never changes (the same one again) mustn't stall the chase.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.awaitingSeek?.token == token else { return }
                            self.finishSeek(shown: nil)
                        }
                    }
                }
            }
        }
    }

    private func matches(_ frame: Int?, _ target: FrameChaser.Target) -> Bool {
        guard let frame else { return false }
        if target.exact { return frame == target.frame }
        let fps = session.project.settings.fps.framesPerSecond
        return abs(frame - target.frame) <= Int((target.tolerance.seconds * fps).rounded(.up))
    }

    /// The awaited seek's frame is on screen (at `shown`), or it gave up.
    private func finishSeek(shown: Double?) {
        guard let awaiting = awaitingSeek else { return }
        awaitingSeek = nil
        if let shown {
            let at = renderer.nextVsync(after: shown)
            serveScrubRequests(upTo: awaiting.target.sequence, shown: at)
            servedFast(at: at)
        } else {
            landedSequence = max(landedSequence ?? 0, awaiting.target.sequence)
        }
        awaiting.done()
    }

    private func chaseShuttle(_ frame: Int) {
        guard frame < compositionEndFrame else { renderer.setSource(.black); return }
        showOutput()
        let fps = session.project.settings.fps
        chaser.chase(.init(frame: frame, tolerance: FrameChaser.tolerance(speed: rate * fps.framesPerSecond, fps: fps), sequence: scrubSequence))
    }

    private func serveScrubRequests(upTo sequence: Int, shown: Double) {
        guard !scrubRequests.isEmpty else { return }
        var remaining: [(sequence: Int, time: Double, frame: Int)] = []
        for request in scrubRequests {
            if request.sequence <= sequence {
                EditorLog.shared.log("scrub", "request=\(EditorLog.ms(request.time)) shown=\(EditorLog.ms(shown)) latency=\(EditorLog.ms(shown - request.time)) frame=\(request.frame)")
            } else {
                remaining.append(request)
            }
        }
        scrubRequests = remaining
    }

    // MARK: Rates and clocks

    private func setRate(_ newRate: Double) {
        guard !tornDown else { return }
        if swap != nil { cancelSwap() }
        stopClock(keepActivity: true)
        guard newRate != 0 else { endActivity(); onStateChange?(); return }
        var start = session.playhead
        if newRate > 0, start >= projectEndFrame { start = 0; write(playhead: 0) }
        if newRate < 0, start <= 0 { stopClock(); onStateChange?(); return }
        rate = newRate
        generation += 1
        beginActivity()
        watchdog.start()
        if start >= compositionEndFrame || active.item == nil {
            enterBlackTail(at: start, host: EditorLog.now)
        } else if canPlayNatively(newRate) {
            startNative(at: start)
        } else {
            startEmulated(at: start)
        }
        if rebuildNeeded { scheduleRebuild() }
        onStateChange?()
    }

    private func canPlayNatively(_ rate: Double) -> Bool {
        guard let item = active.item else { return false }
        if rate > 0 { return rate <= 2 || item.canPlayFastForward }
        if rate == -1 { return item.canPlayReverse }
        return item.canPlayFastReverse
    }

    private func startNative(at frame: Int) {
        guard let output = active.output, let built else { return }
        mode = .native
        showOutput()
        chaser.reset()
        let fps = built.project.settings.fps
        let time = fps.time(ofFrame: frame)
        let player = active.player
        let shuttleAudio = !(rate == 1 || rate == 2)
        player.isMuted = shuttleAudio
        if CMTimeCompare(player.currentTime(), time) != 0 {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.rate = Float(rate)
        renderer.setClock(.player(output, rate: rate, generation: generation), shuttleAudio: shuttleAudio)
    }

    private func startEmulated(at frame: Int) {
        mode = .emulated
        renderer.setClock(.virtual(startHost: EditorLog.now, startFrame: Double(frame), rate: rate,
                                   range: 0...projectEndFrame, generation: generation), shuttleAudio: true)
    }

    private func enterBlackTail(at frame: Int, host: Double) {
        mode = .blackTail
        active.player.pause()
        renderer.setSource(.black)
        let lower = rate < 0 ? compositionEndFrame : 0
        renderer.setClock(.virtual(startHost: host, startFrame: Double(frame), rate: rate,
                                   range: lower...max(lower, projectEndFrame), generation: generation),
                          shuttleAudio: !(rate == 1 || rate == 2))
    }

    /// The clock left its range: the composition's end, the project's end, or the start.
    private func reachedBoundary(host: Double) {
        let fps = session.project.settings.fps
        switch mode {
        case .native where rate > 0:
            if projectEndFrame > compositionEndFrame {
                generation += 1
                write(playhead: compositionEndFrame)
                enterBlackTail(at: compositionEndFrame, host: host)
            } else {
                reachedEnd()
            }
        case .blackTail where rate < 0:
            // Back into the composition from the black.
            let rate = self.rate
            stopClock(keepActivity: true)
            let frame = max(0, compositionEndFrame - 1)
            write(playhead: frame)
            show(frame: frame, tolerance: .zero)
            setRate(rate)
        case .blackTail, .emulated:
            if rate > 0 { reachedEnd() } else { stopClock(); write(playhead: 0); show(frame: 0, tolerance: .zero); onStateChange?() }
        case .native:
            stopClock()
            write(playhead: 0)
            onStateChange?()
        case .paused:
            break
        }
        _ = fps
    }

    private func reachedEnd() {
        let rate = self.rate
        stopClock(keepActivity: loops)
        if loops {
            write(playhead: 0)
            show(frame: 0, tolerance: .zero)
            setRate(rate)
        } else {
            write(playhead: projectEndFrame)
            if compositionEndFrame < projectEndFrame { renderer.setSource(.black) }
            onStateChange?()
        }
    }

    /// Pauses whatever is running and leaves the picture where it is.
    private func stopClock(keepActivity: Bool = false) {
        let wasRunning = rate != 0
        rate = 0
        generation += 1
        for lane in lanes {
            lane.player.pause()
            lane.player.isMuted = false
        }
        if mode == .native, let output = active.output {
            // Land exactly on the frame the clock reached.
            let time = output.itemTime(forHostTime: EditorLog.now)
            if let built, time.isNumeric {
                let frame = max(0, min(built.project.settings.fps.frame(at: time), projectEndFrame))
                write(playhead: frame)
                if frame < compositionEndFrame { chaser.chase(.init(frame: frame, tolerance: .zero, sequence: scrubSequence)) }
            }
        }
        mode = .paused
        renderer.setClock(.stopped, shuttleAudio: false)
        scrubAudio.silence()
        if wasRunning, !keepActivity { endActivity() }
        if !keepActivity { watchdog.stop() }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
                                                         reason: "Video editor playback")
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Scrub audio

    private func updateScrubMix(_ project: Project) {
        scrubMix = ScrubMix(project: project)
        let sampleRate = project.settings.sampleRate
        let library = session.library
        for id in scrubMix.mediaIDs {
            guard let media = project.media(id), scrubPCMPaths[id] != media.path, scrubLoads[id] == nil else { continue }
            scrubLoads[id] = Task { [weak self] in
                let pcm = try? await library.scrubAudio(media, sampleRate: sampleRate)
                guard let self, !Task.isCancelled else { return }
                self.scrubLoads[id] = nil
                if let pcm {
                    self.scrubPCM[id] = pcm
                    self.scrubPCMPaths[id] = media.path
                    self.scrubAudio.update(mix: self.scrubMix, audio: self.scrubPCM)
                }
            }
        }
        scrubAudio.update(mix: scrubMix, audio: scrubPCM)
    }

    // MARK: Snapshots

    /// The frame on screen as an image, for snapshots of a window whose video layer didn't composite.
    func currentImage() -> CGImage? { renderer.currentImage() }
}

/// One of the engine's two players, with its item and video output.
@MainActor
private final class Lane {
    let index: Int
    let player = AVPlayer()
    private(set) var item: AVPlayerItem?
    private(set) var output: AVPlayerItemVideoOutput?
    var built: BuiltComposition?
    private var status: NSKeyValueObservation?

    init(index: Int) {
        self.index = index
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        player.allowsExternalPlayback = false
    }

    static let pixelAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    /// Loads a composition, calling `ready` once the item can seek and play.
    func load(_ built: BuiltComposition, seekTo time: CMTime? = nil, ready: @escaping () -> Void) {
        clear()
        // The composition is already loaded: nothing for the item to wait on.
        let item = AVPlayerItem(asset: built.composition, automaticallyLoadedAssetKeys: [])
        item.videoComposition = built.videoComposition
        item.audioMix = built.audioMix
        item.preferredForwardBufferDuration = 0.1
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: Self.pixelAttributes)
        output.suppressesPlayerRendering = true
        item.add(output)
        self.item = item
        self.output = output
        self.built = built
        var fired = false
        status = item.observe(\.status, options: [.initial, .new]) { item, _ in
            guard item.status == .readyToPlay else { return }
            EditorLog.shared.log("swapstep", "itemready")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard !fired else { return }
                    fired = true
                    ready()
                }
            }
        }
        player.replaceCurrentItem(with: item)
        if let time { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    func clear() {
        status = nil
        player.pause()
        player.isMuted = false
        if let item, let output { item.remove(output) }
        player.replaceCurrentItem(with: nil)
        item = nil
        output = nil
        built = nil
    }
}
