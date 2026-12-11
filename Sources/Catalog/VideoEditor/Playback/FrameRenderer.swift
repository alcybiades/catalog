import AVFoundation
import AppKit
import QuartzCore

/// Puts decoded frames on screen at the display's refresh rate, on its own
/// thread so nothing on the main thread can make the picture hitch.
///
/// Each vsync (a `CADisplayLink` on the render thread's run loop) it asks
/// the current source, an `AVPlayerItemVideoOutput`, for the frame due at
/// that vsync and, when there is a new one, sets the display layer's
/// contents to its IOSurface (zero copy). Without a new frame the layer
/// keeps the last one: an item swap never flashes. It also reads the clock
/// (the player's, or a virtual one past the composition's end), hands
/// item swaps over on cue, and reports what it showed to the main thread.
final class FrameRenderer: NSObject, @unchecked Sendable {
    /// Where frames come from.
    enum Source {
        case black
        case output(AVPlayerItemVideoOutput, lane: Int)
    }

    /// What drives the playhead.
    enum Clock {
        case stopped
        /// The player's own clock, read through its output.
        case player(AVPlayerItemVideoOutput, rate: Double, generation: Int)
        /// Host time: past the composition's end (black), or emulated shuttle.
        /// Reports a boundary when it leaves `range`.
        case virtual(startHost: Double, startFrame: Double, rate: Double, range: ClosedRange<Int>, generation: Int)
    }

    /// A swap waiting to happen: show `output` once it has the frame at
    /// `itemTime` (paused), or from host time `host` on (playing).
    struct Promotion {
        enum Cue { case frame(CMTime), host(Double) }
        let output: AVPlayerItemVideoOutput
        let lane: Int
        let cue: Cue
        let token: Int
    }

    /// What one vsync did, for the main thread.
    struct Report {
        var shown: (itemTime: CMTime?, host: Double)?
        var frame: (value: Int, generation: Int)?
        var promoted: (lane: Int, token: Int, host: Double)?
        /// The clock passed the composition's end (forward), its start (reverse), or the virtual clock a boundary.
        var boundary: (host: Double, generation: Int)?
        var isEmpty: Bool { shown == nil && frame == nil && promoted == nil && boundary == nil }
    }

    let layer: CALayer
    /// Called on the main thread after any vsync that did something.
    var onReport: ((Report) -> Void)?
    /// Called on the render thread each vsync while a clock runs: timeline seconds and rate, for shuttle audio.
    var onShuttleAudio: ((_ seconds: Double, _ rate: Double) -> Void)?

    private let lock = NSLock()
    // Guarded by `lock`:
    private var source: Source = .black
    private var clock: Clock = .stopped
    private var promotion: Promotion?
    private var fps = FrameRate.fps30
    private var compositionEnd = CMTime.zero
    private var projectEnd = 0
    private var shuttleAudio = false
    private var awakeUntil = 0.0
    private var lastLinkTick = 0.0
    private var linkInterval = 1.0 / 60

    // Render thread only:
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var link: CADisplayLink?
    private var fallback: Timer?
    private var poll: Timer?
    private var hurryUntil = 0.0
    private var showingBlack = false
    private var recent: [CVPixelBuffer] = []
    private var lastShownTime: CMTime?
    private var boundaryPosted = -1
    private var lastPostedFrame: (Int, Int)?
    private var lastSourceIdentity: ObjectIdentifier?

    init(layer: CALayer) {
        self.layer = layer
        super.init()
    }

    // MARK: Lifecycle (main thread)

    /// Starts the render thread with a display link for `view`'s display.
    @MainActor func start(for view: NSView) {
        guard thread == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(linkTick(_:)))
        let started = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { started.signal(); return }
            self.runLoop = CFRunLoopGetCurrent()
            link.add(to: .current, forMode: .common)
            self.link = link
            // Test windows sit behind others, where a display link may idle: a timer covers for it.
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.fallbackTick() }
            RunLoop.current.add(timer, forMode: .common)
            self.fallback = timer
            // While a seek or swap waits for its frame, look every 2 ms rather
            // than each vsync, so it goes up the moment it's decoded.
            let poll = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in self?.pollTick() }
            RunLoop.current.add(poll, forMode: .common)
            self.poll = poll
            started.signal()
            while !Thread.current.isCancelled {
                CFRunLoopRunInMode(.defaultMode, 1, false)
            }
            link.invalidate()
            timer.invalidate()
            self.poll?.invalidate()
            self.poll = nil
            self.link = nil
            self.fallback = nil
            self.recent.removeAll()
        }
        thread.name = "Catalog video frames"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        started.wait()
    }

    /// Stops the thread and its display link (the window closed).
    func stop() {
        guard let thread else { return }
        thread.cancel()
        if let runLoop { CFRunLoopStop(runLoop); CFRunLoopWakeUp(runLoop) }
        self.thread = nil
        onReport = nil
        onShuttleAudio = nil
    }

    // MARK: State (any thread)

    func configure(fps: FrameRate, compositionEnd: CMTime, projectEnd: Int) {
        lock.lock()
        self.fps = fps
        self.compositionEnd = compositionEnd
        self.projectEnd = projectEnd
        lock.unlock()
        wake()
    }

    func setSource(_ source: Source) {
        lock.lock()
        self.source = source
        lock.unlock()
        wake()
    }

    func setClock(_ clock: Clock, shuttleAudio: Bool) {
        lock.lock()
        self.clock = clock
        self.shuttleAudio = shuttleAudio
        lastPostedFrame = nil
        lock.unlock()
        wake()
    }

    func promote(_ promotion: Promotion?) {
        lock.lock()
        self.promotion = promotion
        lock.unlock()
        wake()
    }

    var currentSourceLane: Int? {
        lock.lock(); defer { lock.unlock() }
        if case .output(_, let lane) = source { return lane }
        return nil
    }

    /// Keeps pulling frames for a while (a seek or swap is under way).
    func wake(for seconds: Double = 1.0) {
        lock.lock()
        awakeUntil = max(awakeUntil, CACurrentMediaTime() + seconds)
        lock.unlock()
        if let link, link.isPaused { link.isPaused = false }
    }

    /// Polls for the next frame every 2 ms for a while (paused: a seek or swap is waiting for it).
    func hurry(for seconds: Double = 0.4) {
        lock.lock()
        hurryUntil = max(hurryUntil, CACurrentMediaTime() + seconds)
        lock.unlock()
        wake(for: seconds + 0.2)
    }

    /// Pulls now, between vsyncs, so a landed seek reaches the screen a refresh sooner.
    func pullNow() {
        guard let thread else { return }
        perform(#selector(immediateTick), on: thread, with: nil, waitUntilDone: false)
    }

    /// The next vsync at or after `host`.
    func nextVsync(after host: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard lastLinkTick > 0, linkInterval > 0 else { return host }
        let steps = max(0, ((host - lastLinkTick) / linkInterval).rounded(.up))
        return lastLinkTick + steps * linkInterval
    }

    /// The frame on screen, as an image (snapshots).
    func currentImage() -> CGImage? {
        guard let buffer = lock.withLock({ recentShown }) else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent)
    }
    private var recentShown: CVPixelBuffer?

    // MARK: Render thread

    @objc private func linkTick(_ link: CADisplayLink) {
        lock.lock()
        lastLinkTick = link.timestamp
        linkInterval = max(1.0 / 240, link.targetTimestamp - link.timestamp)
        lock.unlock()
        tick(targetHost: link.targetTimestamp, fromLink: true)
    }

    private func fallbackTick() {
        let now = CACurrentMediaTime()
        let (stale, needed) = lock.withLock { () -> (Bool, Bool) in
            var running = false
            switch clock {
            case .stopped: break
            case .player(_, let rate, _), .virtual(_, _, let rate, _, _): running = rate != 0
            }
            return (now - lastLinkTick > 0.05, running || promotion != nil || now < awakeUntil)
        }
        guard stale, needed else { return }
        tick(targetHost: now + 1.0 / 60, fromLink: false)
    }

    private func pollTick() {
        let now = CACurrentMediaTime()
        let (hurrying, running) = lock.withLock { () -> (Bool, Bool) in
            var running = false
            switch clock {
            case .stopped: break
            case .player(_, let rate, _), .virtual(_, _, let rate, _, _): running = rate != 0
            }
            return (now < hurryUntil, running)
        }
        guard hurrying, !running else { return }
        tick(targetHost: now, fromLink: false)
    }

    @objc private func immediateTick() {
        tick(targetHost: CACurrentMediaTime(), fromLink: false)
    }

    private func tick(targetHost: Double, fromLink: Bool) {
        lock.lock()
        let source = self.source, clock = self.clock, promotion = self.promotion
        let fps = self.fps, compositionEnd = self.compositionEnd, projectEnd = self.projectEnd, shuttleAudio = self.shuttleAudio
        let awake = targetHost < awakeUntil
        lock.unlock()

        var report = Report()
        var active = source

        if let promotion {
            var ready = false
            switch promotion.cue {
            case .frame(let time):
                ready = promotion.output.hasNewPixelBuffer(forItemTime: time)
            case .host(let host):
                ready = targetHost >= host - 0.002
            }
            if ready {
                active = .output(promotion.output, lane: promotion.lane)
                lock.lock()
                if self.promotion?.token == promotion.token {
                    self.source = active
                    self.promotion = nil
                    if case .player(_, let rate, let generation) = self.clock {
                        self.clock = .player(promotion.output, rate: rate, generation: generation)
                    }
                }
                lock.unlock()
                report.promoted = (promotion.lane, promotion.token, targetHost)
            }
        }

        let playing: Bool
        switch clock {
        case .stopped: playing = false
        case .player(_, let rate, _), .virtual(_, _, let rate, _, _): playing = rate != 0
        }

        switch active {
        case .black:
            if !showingBlack {
                showingBlack = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.contents = nil
                CATransaction.commit()
                recentShown = nil
                report.shown = (nil, targetHost)
            }
            lastSourceIdentity = nil
        case .output(let output, _):
            let identity = ObjectIdentifier(output)
            if identity != lastSourceIdentity { lastShownTime = nil; lastSourceIdentity = identity }
            let time = output.itemTime(forHostTime: targetHost)
            if output.hasNewPixelBuffer(forItemTime: time) {
                var displayed = CMTime.invalid
                if let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayed) {
                    show(buffer)
                    report.shown = (displayed, targetHost)
                    if playing { logFrame(displayed, host: targetHost, fps: fps, clock: clock) }
                    lastShownTime = displayed
                }
            }
        }

        // The playhead, from the clock.
        switch clock {
        case .stopped:
            break
        case .player(let output, let rate, let generation):
            let time = output.itemTime(forHostTime: targetHost)
            if time.isNumeric {
                var frame = fps.frame(at: time)
                if rate > 0, CMTimeCompare(time, compositionEnd) >= 0 {
                    frame = fps.frame(at: compositionEnd)
                    if boundaryPosted != generation { boundaryPosted = generation; report.boundary = (targetHost, generation) }
                } else if rate < 0, time.seconds <= 0.0005 {
                    frame = 0
                    if boundaryPosted != generation { boundaryPosted = generation; report.boundary = (targetHost, generation) }
                }
                frame = max(0, min(frame, max(projectEnd, 0)))
                post(frame, generation, into: &report)
                if shuttleAudio { onShuttleAudio?(time.seconds, rate) }
            }
        case .virtual(let startHost, let startFrame, let rate, let range, let generation):
            let position = startFrame + (targetHost - startHost) * fps.framesPerSecond * rate
            var frame = Int(position.rounded(.down))
            let crossed = rate > 0 ? frame >= range.upperBound : rate < 0 ? frame <= range.lowerBound : false
            if crossed, boundaryPosted != generation { boundaryPosted = generation; report.boundary = (targetHost, generation) }
            frame = max(range.lowerBound, min(frame, range.upperBound))
            post(frame, generation, into: &report)
            if shuttleAudio { onShuttleAudio?(position / fps.framesPerSecond, rate) }
        }

        if !report.isEmpty, let onReport {
            let delivered = report
            DispatchQueue.main.async { onReport(delivered) }
        }
        // Idle: nothing playing, nothing pending: let the link sleep.
        if fromLink, !playing, promotion == nil, !awake, let link { link.isPaused = true }
    }

    private func post(_ frame: Int, _ generation: Int, into report: inout Report) {
        if let last = lastPostedFrame, last == (frame, generation) { return }
        lastPostedFrame = (frame, generation)
        report.frame = (frame, generation)
    }

    private func show(_ buffer: CVPixelBuffer) {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = surface
        CATransaction.commit()
        showingBlack = false
        // Keep the last few alive so their surfaces aren't recycled while on screen.
        recent.append(buffer)
        if recent.count > 3 { recent.removeFirst() }
        lock.withLock { recentShown = buffer }
    }

    private var droppedTotal = 0

    private func logFrame(_ time: CMTime, host: Double, fps: FrameRate, clock: Clock) {
        guard EditorLog.shared.isEnabled, time.isNumeric else { return }
        var rate = 1.0
        if case .player(_, let r, _) = clock { rate = r }
        EditorLog.shared.log("frame", String(format: "t=%.4f host=%.4f", time.seconds, host))
        guard let last = lastShownTime, last.isNumeric, abs(rate) <= 2 else { return }
        let step = fps.seconds(ofFrame: 1) * abs(rate)
        let delta = abs(time.seconds - last.seconds)
        if delta > step * 1.5 {
            let dropped = Int((delta / step).rounded()) - 1
            droppedTotal += dropped
            EditorLog.shared.log("drop", "n=\(dropped) at=\(String(format: "%.4f", time.seconds))")
        }
    }
}
