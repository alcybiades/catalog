import Foundation

/// Microphone level for the waveform: RMS of a buffer's samples mapped from
/// decibels to 0…1 (silence at -55 dB and below, full at -10 dB), and a
/// rolling history of recent levels for drawing bars.
public struct AudioLevel: Equatable, Sendable {
    public static let floorDecibels: Float = -55
    public static let ceilingDecibels: Float = -10

    public static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }

    public static func normalized(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        let clamped = min(max(decibels, floorDecibels), ceilingDecibels)
        return (clamped - floorDecibels) / (ceilingDecibels - floorDecibels)
    }

    /// The last `capacity` levels, oldest first; new levels ease in so the
    /// bars don't flicker.
    public private(set) var history: [Float]

    public init(capacity: Int = 40) {
        history = Array(repeating: 0, count: capacity)
    }

    public mutating func push(_ level: Float) {
        let previous = history.last ?? 0
        let eased = level > previous ? level : previous * 0.55 + level * 0.45
        history.removeFirst()
        history.append(min(max(eased, 0), 1))
    }

    public mutating func reset() { history = Array(repeating: 0, count: history.count) }
}
