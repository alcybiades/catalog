import AVFoundation
import QuartzCore
import os

/// Sound while scrubbing and in reverse or fast shuttle, as Resolve makes
/// it: each new position plays a short Hann-windowed grain (48 ms) of
/// everything audible there, mixed from the media's memory-mapped scrub
/// audio. While the position keeps moving, grains follow one another a
/// quarter grain (12 ms) apart, so they overlap-add into continuous
/// tape-like sound (between pointer events the position is carried on at
/// the scrub's speed for up to 50 ms); each
/// reads the media at the scrub's speed and direction (faster is higher,
/// backwards is reversed). When the position stops, the sound stops.
///
/// The output is an `AVAudioSourceNode` (lower latency than a player node:
/// the newest grain is picked up by the very next render). Grains are mixed
/// on a high-priority serial queue into preallocated slots; the render
/// callback only sums slots under an unfair lock, never allocating.
///
/// Forward 1× and 2× playback uses AVPlayer's own audio; the playback engine
/// keeps this silent then (and mutes the player while this sounds).
final class ScrubAudioEngine: @unchecked Sendable {
    /// Grain length in seconds (half of it is the hop between grains).
    static let grainSeconds = 0.048
    private static let slotCount = 8

    let sampleRate: Int
    let grainLength: Int
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode!
    private let queue = DispatchQueue(label: "catalog.scrub-audio", qos: .userInteractive)

    // Shared with the render thread, under `lock`.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let buffers: UnsafeMutablePointer<Float>
    private let starts: UnsafeMutablePointer<Int64>
    /// 0 free, 1 scheduled.
    private let states: UnsafeMutablePointer<UInt8>
    private let requests: UnsafeMutablePointer<Double>
    private let reported: UnsafeMutablePointer<Bool>
    private var head: Int64 = 0
    private var clock: GrainClock
    private let latencies: UnsafeMutablePointer<Double>
    private var latencyCount = 0
    private var outputLatency: Double = 0
    private let ticksToSeconds: Double

    // Producer state, on `queue`.
    private let scratch: UnsafeMutablePointer<Float>
    private var running = false
    private var lastGrain = 0.0
    private var idleTimer: DispatchSourceTimer?
    /// The newest request not yet produced (coalesces bursts).
    private let requestLock = NSLock()
    private var newest: (seconds: Double, rate: Double, request: Double)?
    private var producing = false
    /// The newest position and when it came, to carry it on between events.
    private var latest: (seconds: Double, rate: Double, time: Double)?
    private var flowTimer: DispatchSourceTimer?

    // What to mix, set from the main thread.
    private let mixLock = NSLock()
    private var mix = ScrubMix.empty
    private var audio: [String: ScrubAudio] = [:]
    private var tornDown = false

    init(sampleRate: Int = 48_000) {
        self.sampleRate = sampleRate
        grainLength = Int((Self.grainSeconds * Double(sampleRate) / 2).rounded()) * 2
        clock = GrainClock(length: grainLength)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        buffers = .allocate(capacity: Self.slotCount * grainLength * 2)
        buffers.initialize(repeating: 0, count: Self.slotCount * grainLength * 2)
        starts = .allocate(capacity: Self.slotCount)
        starts.initialize(repeating: 0, count: Self.slotCount)
        states = .allocate(capacity: Self.slotCount)
        states.initialize(repeating: 0, count: Self.slotCount)
        requests = .allocate(capacity: Self.slotCount)
        requests.initialize(repeating: 0, count: Self.slotCount)
        reported = .allocate(capacity: Self.slotCount)
        reported.initialize(repeating: true, count: Self.slotCount)
        latencies = .allocate(capacity: 64)
        latencies.initialize(repeating: 0, count: 64)
        scratch = .allocate(capacity: grainLength * 2)
        scratch.initialize(repeating: 0, count: grainLength * 2)
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        ticksToSeconds = Double(info.numer) / Double(info.denom) / 1e9

        let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)!
        source = AVAudioSourceNode(format: format) { [unowned self] silence, timestamp, frameCount, list in
            self.render(silence: silence, timestamp: timestamp, frames: Int(frameCount), list: list)
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
    }

    deinit {
        lock.deinitialize(count: 1); lock.deallocate()
        buffers.deallocate(); starts.deallocate(); states.deallocate(); requests.deallocate()
        reported.deallocate(); latencies.deallocate(); scratch.deallocate()
    }

    // MARK: Main thread

    /// What sounds where (after each edit), and the media's decoded audio.
    func update(mix: ScrubMix, audio: [String: ScrubAudio]) {
        mixLock.lock()
        self.mix = mix
        self.audio = audio
        mixLock.unlock()
    }

    /// Starts the output ahead of the first grain (a scrub is beginning).
    func warmUp() {
        queue.async { self.startIfNeeded() }
    }

    /// A new scrub position: timeline second `seconds`, moving at `rate`
    /// (timeline seconds per second; its sign is the direction). Any thread.
    func scrub(toSeconds seconds: Double, rate: Double, requestTime: Double = EditorLog.now) {
        requestLock.lock()
        let earliest = newest.map { min($0.request, requestTime) } ?? requestTime
        newest = (seconds, rate, earliest)
        let schedule = !producing
        producing = true
        requestLock.unlock()
        if schedule { queue.async { self.produce() } }
    }

    /// Drops grains not yet started; the one sounding fades out as it ends.
    func silence() {
        requestLock.lock()
        newest = nil
        requestLock.unlock()
        os_unfair_lock_lock(lock)
        for slot in 0..<Self.slotCount where states[slot] == 1 && starts[slot] >= head { states[slot] = 0 }
        os_unfair_lock_unlock(lock)
    }

    /// Stops the output for good (the window closed). Waits for the render thread to stop.
    func tearDown() {
        queue.sync {
            tornDown = true
            idleTimer?.cancel()
            idleTimer = nil
            flowTimer?.cancel()
            flowTimer = nil
            if running { engine.stop() }
            running = false
            engine.detach(source)
        }
    }

    // MARK: Producer

    private func startIfNeeded() {
        guard !running, !tornDown else { return }
        configureLowLatency()
        engine.prepare()
        do { try engine.start() } catch {
            EditorLog.shared.log("scrubaudio", "error=\"\(error.localizedDescription)\"")
            return
        }
        running = true
        outputLatency = engine.outputNode.presentationLatency
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.idleCheck() }
        idleTimer = timer
        timer.resume()
        let flow = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        flow.schedule(deadline: .now(), repeating: .milliseconds(3), leeway: .microseconds(500))
        flow.setEventHandler { [weak self] in self?.keepFlowing() }
        flowTimer = flow
        flow.resume()
    }

    /// A 256-frame I/O buffer (5 ms at 48 kHz) instead of the default 512.
    private func configureLowLatency() {
        guard let unit = engine.outputNode.audioUnit else { return }
        var frames: UInt32 = 256
        AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
    }

    /// Stops the output after a few seconds without grains, and logs latencies.
    private func idleCheck() {
        drainLatencies()
        guard running, EditorLog.now - lastGrain > 6 else { return }
        engine.stop()
        running = false
        idleTimer?.cancel()
        idleTimer = nil
        flowTimer?.cancel()
        flowTimer = nil
        os_unfair_lock_lock(lock)
        for slot in 0..<Self.slotCount { states[slot] = 0 }
        clock.lastStart = nil
        os_unfair_lock_unlock(lock)
    }

    private func produce() {
        requestLock.lock()
        let target = newest
        newest = nil
        producing = false
        requestLock.unlock()
        guard let target, !tornDown else { return }
        startIfNeeded()
        guard running else { return }
        latest = (target.seconds, target.rate, EditorLog.now)
        schedule(at: target.seconds, rate: target.rate, request: target.request)
    }

    /// Between position updates, keeps grains coming at the scrub's speed
    /// (so sparse pointer events still sound continuous), for 50 ms.
    private func keepFlowing() {
        guard running, let latest, EditorLog.now - latest.time < 0.05 else { return }
        os_unfair_lock_lock(lock)
        let head = self.head
        let waiting = (0..<Self.slotCount).contains { states[$0] == 1 && starts[$0] >= head }
        let due = clock.nextStart(head: head) <= head + Int64(sampleRate / 200)
        os_unfair_lock_unlock(lock)
        guard !waiting, due else { return }
        let elapsed = EditorLog.now - latest.time
        schedule(at: latest.seconds + latest.rate * elapsed, rate: latest.rate, request: nil)
    }

    /// Mixes a grain and puts it in the next slot (replacing one not yet started).
    private func schedule(at seconds: Double, rate requested: Double, request: Double?) {
        mixLock.lock()
        let mix = self.mix, audio = self.audio
        mixLock.unlock()
        // Tape speed, kept audible: slow drags still sound, fast ones cap at 4×.
        let magnitude = min(4, max(0.5, abs(requested)))
        let rate = requested < 0 ? -magnitude : magnitude
        mix.render(at: seconds, rate: rate, count: grainLength, audio: audio, into: scratch)
        lastGrain = EditorLog.now
        os_unfair_lock_lock(lock)
        let head = self.head
        var slot = (0..<Self.slotCount).first { states[$0] == 1 && starts[$0] >= head }
        if let waiting = slot {
            if let request { requests[waiting] = reported[waiting] ? request : min(requests[waiting], request); reported[waiting] = false }
        } else {
            slot = (0..<Self.slotCount).first { states[$0] == 0 }
            if let free = slot {
                let start = clock.nextStart(head: head)
                starts[free] = start
                clock.lastStart = start
                requests[free] = request ?? 0
                reported[free] = request == nil
                states[free] = 1
            }
        }
        if let slot { (buffers + slot * grainLength * 2).update(from: scratch, count: grainLength * 2) }
        os_unfair_lock_unlock(lock)
    }

    private func drainLatencies() {
        guard EditorLog.shared.isEnabled else { return }
        os_unfair_lock_lock(lock)
        let values = (0..<latencyCount).map { latencies[$0] }
        latencyCount = 0
        os_unfair_lock_unlock(lock)
        for value in values { EditorLog.shared.log("scrubaudio", "latency=\(EditorLog.ms(value))") }
    }

    // MARK: Render thread

    private func render(silence: UnsafeMutablePointer<ObjCBool>, timestamp: UnsafePointer<AudioTimeStamp>, frames: Int,
                        list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard buffers.count >= 2, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        var mixed = false
        let host = timestamp.pointee.mFlags.contains(.hostTimeValid)
            ? Double(timestamp.pointee.mHostTime) * ticksToSeconds : CACurrentMediaTime()
        os_unfair_lock_lock(lock)
        let head = self.head, end = head + Int64(frames)
        for slot in 0..<Self.slotCount where states[slot] == 1 {
            let start = starts[slot], stop = start + Int64(grainLength)
            guard start < end, stop > head else { continue }
            let from = max(start, head), to = min(stop, end)
            let grain = self.buffers + slot * grainLength * 2
            for sample in from..<to {
                let g = Int(sample - start), o = Int(sample - head)
                left[o] += grain[g * 2]
                right[o] += grain[g * 2 + 1]
            }
            mixed = true
            if !reported[slot], start >= head {
                reported[slot] = true
                if latencyCount < 64 {
                    let sounds = host + Double(start - head) / Double(sampleRate) + outputLatency
                    latencies[latencyCount] = sounds - requests[slot]
                    latencyCount += 1
                }
            }
            if stop <= end { states[slot] = 0 }
        }
        self.head = end
        os_unfair_lock_unlock(lock)
        silence.pointee = ObjCBool(!mixed)
        return noErr
    }
}
