import Foundation

/// Exact rational seconds, `num / den` in lowest terms, for interchange files.
///
/// Timeline positions are whole frames at the project rate and source
/// positions are `RationalTime`s at the media's own timescale; mixing them
/// (a connected clip's offset in its parent's source time, say) needs
/// arithmetic that never rounds. `Double` would drift; this doesn't.
struct ExactTime: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// Numerator and denominator in lowest terms; `den > 0`.
    let num: Int64
    let den: Int64

    init(_ num: Int64, _ den: Int64 = 1) {
        precondition(den != 0, "zero denominator")
        let sign: Int64 = den < 0 ? -1 : 1
        let divisor = Swift.max(Self.gcd(num, den), 1)
        self.num = sign * num / divisor
        self.den = sign * den / divisor
    }

    static let zero = ExactTime(0)

    /// When frame `frame` starts at `rate`: `frame * den / num` seconds.
    init(frames: Int, at rate: FrameRate) {
        self.init(Int64(frames) * Int64(rate.den), Int64(rate.num))
    }

    init(_ time: RationalTime) {
        self.init(time.value, Int64(time.timescale))
    }

    var seconds: Double { Double(num) / Double(den) }
    var isWhole: Bool { den == 1 }

    static func + (a: ExactTime, b: ExactTime) -> ExactTime {
        let divisor = gcd(a.den, b.den)
        let scaleA = b.den / divisor, scaleB = a.den / divisor
        return ExactTime(a.num * scaleA + b.num * scaleB, a.den * scaleA)
    }

    static prefix func - (a: ExactTime) -> ExactTime { ExactTime(-a.num, a.den) }
    static func - (a: ExactTime, b: ExactTime) -> ExactTime { a + (-b) }

    /// `self * n / d`, exact.
    func scaled(_ n: Int64, _ d: Int64) -> ExactTime {
        let g1 = Swift.max(Self.gcd(num, d), 1), g2 = Swift.max(Self.gcd(n, den), 1)
        return ExactTime((num / g1) * (n / g2), (den / g2) * (d / g1))
    }

    /// Whether this lands exactly on a frame boundary of `rate`.
    func isOnFrame(of rate: FrameRate) -> Bool { scaled(Int64(rate.num), Int64(rate.den)).isWhole }

    static func < (a: ExactTime, b: ExactTime) -> Bool { (a - b).num < 0 }

    /// FCPXML's time syntax: `"0s"`, `"5s"`, or `"1001/30000s"`. Written
    /// over `timescale` when it divides evenly (FCP's own habit: every time
    /// in a 29.97 project reads as n/30000), else in lowest terms.
    func fcpxml(timescale: Int64? = nil) -> String {
        if den == 1 { return "\(num)s" }
        if let timescale, timescale > 0, timescale % den == 0 { return "\(num * (timescale / den))/\(timescale)s" }
        return "\(num)/\(den)s"
    }

    var description: String { fcpxml() }

    static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var (x, y) = (Swift.abs(a), Swift.abs(b))
        while y != 0 { (x, y) = (y, x % y) }
        return x
    }

    /// Parses FCPXML's time syntax (`"5s"`, `"1001/30000s"`); nil otherwise.
    static func parse(_ text: String) -> ExactTime? {
        guard text.hasSuffix("s") else { return nil }
        let body = text.dropLast()
        let parts = body.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let num = Int64(parts[0]) else { return nil }
        let den = parts.count == 2 ? Int64(parts[1]) : 1
        guard let den, den > 0 else { return nil }
        return ExactTime(num, den)
    }
}
