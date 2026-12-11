import CoreMedia
import Foundation

/// Chase seeking for scrubs: at most one seek in flight, and when it lands
/// the newest target goes next, so the picture chases the pointer instead
/// of queueing behind it. Targets that arrive while a seek runs replace one
/// another; a target equal to the one in flight (and no less exact) is
/// dropped.
///
/// Each target carries the sequence number of the pointer step that asked
/// for it, so latency can be measured from the step to the frame it got.
/// Main thread only; the seek itself may finish on any thread as long as
/// `done` is called back on the main thread.
@MainActor
final class FrameChaser {
    struct Target: Equatable {
        var frame: Int
        /// Zero tolerance, else `tolerance` either side.
        var tolerance: CMTime
        var sequence: Int
        var exact: Bool { tolerance == .zero }
    }

    typealias Seek = (_ target: Target, _ done: @escaping () -> Void) -> Void
    private let seek: Seek
    private(set) var inFlight: Target?
    private(set) var pending: Target?
    /// A seek finished; its target's frame is decoded (the video output has it).
    var onLanded: ((Target) -> Void)?
    /// The last seek landed and nothing waits.
    var onIdle: (() -> Void)?
    /// How many seeks were issued, and how many targets were replaced unsent (for tests and logs).
    private(set) var issued = 0
    private(set) var coalesced = 0

    init(seek: @escaping Seek) { self.seek = seek }

    var isIdle: Bool { inFlight == nil && pending == nil }
    /// The newest target asked for.
    var target: Target? { pending ?? inFlight }

    /// Asks for `target`. `force` sends it even if the same frame is in
    /// flight (the picture changed under it: an edit).
    func chase(_ target: Target, force: Bool = false) {
        if !force, pending == nil, let inFlight, inFlight.frame == target.frame, inFlight.exact || !target.exact {
            // Already on its way; the landing will serve this step too.
            self.inFlight?.sequence = max(inFlight.sequence, target.sequence)
            return
        }
        if pending != nil { coalesced += 1 }
        pending = target
        if inFlight == nil { next() }
    }

    /// Forgets anything waiting; the running seek still lands.
    func reset() { pending = nil }

    private func next() {
        guard let target = pending else {
            inFlight = nil
            onIdle?()
            return
        }
        pending = nil
        inFlight = target
        issued += 1
        seek(target) { [weak self] in
            guard let self else { return }
            if let landed = self.inFlight { self.onLanded?(landed) }
            self.next()
        }
    }

    // MARK: Policy

    /// Pointer speeds below this many times real time seek exactly.
    static let exactSpeedFactor = 1.5

    /// Exact (zero tolerance) when the pointer is slow or stopped; while it
    /// moves fast, a tolerance growing with its speed (a twentieth of a
    /// second's travel, at least 2 frames and at most half a second), so
    /// long-GOP media can land on nearby frames that decode quickly.
    static func tolerance(speed framesPerSecond: Double, fps: FrameRate) -> CMTime {
        let rate = fps.framesPerSecond
        guard abs(framesPerSecond) >= rate * exactSpeedFactor else { return .zero }
        let frames = min(rate * 0.5, max(2, abs(framesPerSecond) * 0.05))
        return CMTime(seconds: frames / rate, preferredTimescale: 600)
    }
}

/// The pointer's speed along the timeline, in frames per second, from its
/// last few positions (a short window, so it settles to zero quickly when
/// the pointer stops).
struct ScrubVelocity {
    private var samples: [(time: Double, frame: Double)] = []
    /// Seconds of history used.
    var window = 0.08

    mutating func add(frame: Double, at time: Double) {
        samples.append((time, frame))
        samples.removeAll { time - $0.time > window }
        if samples.count > 16 { samples.removeFirst(samples.count - 16) }
    }

    mutating func reset() { samples.removeAll() }

    /// Frames per second (signed); zero with fewer than two samples.
    func speed(at now: Double) -> Double {
        guard let first = samples.first, let last = samples.last, last.time > first.time else { return 0 }
        // Stale: the pointer hasn't moved for a while.
        if now - last.time > window { return 0 }
        return (last.frame - first.frame) / (last.time - first.time)
    }
}
