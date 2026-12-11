import CoreMedia

/// A project frame rate as an exact fraction, `num / den` frames per second.
///
/// Timeline positions are whole frames at this rate, so they convert to
/// `CMTime` without rounding: frame `n` starts at `n * den / num` seconds.
///
/// In JSON a whole rate is a number (`30`) and a fractional one a string
/// (`"30000/1001"`). Decoding also accepts the usual decimal spellings
/// (`29.97`, `23.976`, `59.94`) so a hand-written file can say what it means.
struct FrameRate: Hashable, Sendable, CustomStringConvertible {
    var num: Int
    var den: Int

    init(_ num: Int, _ den: Int = 1) {
        let divisor = Self.gcd(num, den)
        self.num = num / max(divisor, 1)
        self.den = den / max(divisor, 1)
    }

    static let fps24 = FrameRate(24)
    static let fps25 = FrameRate(25)
    static let fps30 = FrameRate(30)
    static let fps60 = FrameRate(60)
    static let fps23_976 = FrameRate(24000, 1001)
    static let fps29_97 = FrameRate(30000, 1001)
    static let fps59_94 = FrameRate(60000, 1001)
    /// The rates a project may use, in menu order.
    static let standard: [FrameRate] = [.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps59_94, .fps60]

    var framesPerSecond: Double { Double(num) / Double(den) }
    /// The length of one frame.
    var frameDuration: CMTime { CMTime(value: CMTimeValue(den), timescale: CMTimeScale(num)) }

    /// When frame `frame` starts. Exact: no rounding for any standard rate.
    func time(ofFrame frame: Int) -> CMTime {
        CMTime(value: CMTimeValue(frame) * CMTimeValue(den), timescale: CMTimeScale(num))
    }

    /// The frame showing at `time` (the last frame that starts at or before it).
    func frame(at time: CMTime) -> Int {
        frame(atSeconds: time.seconds)
    }

    /// The frame showing at `seconds`, tolerating the float error of a
    /// time that was meant to land exactly on a frame boundary.
    func frame(atSeconds seconds: Double) -> Int {
        Int((seconds * framesPerSecond + 1e-6).rounded(.down))
    }

    /// The nearest frame boundary to `seconds`.
    func nearestFrame(toSeconds seconds: Double) -> Int {
        Int((seconds * framesPerSecond).rounded())
    }

    func seconds(ofFrame frame: Int) -> Double { Double(frame) * Double(den) / Double(num) }

    /// The standard rate closest to a measured one (a container's nominal or
    /// average rate, which is approximate for variable-frame-rate phone video).
    static func nearestStandard(to fps: Double) -> FrameRate {
        guard fps.isFinite, fps > 0 else { return .fps30 }
        return standard.min { abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps) } ?? .fps30
    }

    var description: String { den == 1 ? "\(num)" : "\(num)/\(den)" }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? abs(a) : gcd(b, a % b) }
}

extension FrameRate: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let whole = try? container.decode(Int.self) {
            self.init(whole)
        } else if let decimal = try? container.decode(Double.self) {
            // 29.97 and friends name the NTSC rates; anything else must be whole.
            if let match = Self.standard.first(where: { abs($0.framesPerSecond - decimal) < 0.01 }) {
                self = match
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription:
                    "frame rate \(decimal) is not one of 23.976, 24, 25, 29.97, 30, 59.94, 60")
            }
        } else {
            let text = try container.decode(String.self)
            let parts = text.split(separator: "/").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (1...2).contains(parts.count), let num = parts[0], num > 0,
                  let den = parts.count == 2 ? parts[1] : 1, den > 0 else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription:
                    "frame rate \"\(text)\" should be a number like 30 or a fraction like \"30000/1001\"")
            }
            self.init(num, den)
        }
        guard num > 0, den > 0 else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "frame rate must be positive")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if den == 1 { try container.encode(num) } else { try container.encode(description) }
    }
}

/// A position in source media: rational seconds, `value / timescale`, like
/// `CMTime` but Codable. Media has its own time base, so source positions
/// are kept exact rather than rounded to project frames.
///
/// JSON: `{"value": 1001, "timescale": 30000}`. A plain number of seconds
/// (`1.5`) is accepted when decoding and stored at microsecond precision.
struct RationalTime: Hashable, Sendable, Comparable {
    var value: Int64
    var timescale: Int32

    static let zero = RationalTime(value: 0, timescale: 1)

    init(value: Int64, timescale: Int32) {
        self.value = value
        self.timescale = max(timescale, 1)
    }

    init(_ time: CMTime) {
        guard time.isNumeric else { self = .zero; return }
        self.init(value: time.value, timescale: time.timescale)
    }

    init(seconds: Double) {
        self.init(CMTime(seconds: seconds, preferredTimescale: 1_000_000))
    }

    var cmTime: CMTime { CMTime(value: value, timescale: timescale) }
    var seconds: Double { Double(value) / Double(timescale) }

    /// This time moved by `frames` frames of `rate`, kept exact.
    func adding(frames: Int, at rate: FrameRate) -> RationalTime {
        RationalTime(CMTimeAdd(cmTime, rate.time(ofFrame: frames)))
    }

    static func < (a: RationalTime, b: RationalTime) -> Bool { CMTimeCompare(a.cmTime, b.cmTime) < 0 }
    static func == (a: RationalTime, b: RationalTime) -> Bool { CMTimeCompare(a.cmTime, b.cmTime) == 0 }
    func hash(into hasher: inout Hasher) { hasher.combine(seconds) }
}

extension RationalTime: Codable {
    private enum Keys: String, CodingKey { case value, timescale }

    init(from decoder: Decoder) throws {
        if let seconds = try? decoder.singleValueContainer().decode(Double.self) {
            guard seconds.isFinite, seconds >= 0 else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "time must be zero or more seconds"))
            }
            self.init(seconds: seconds)
            return
        }
        let container = try decoder.container(keyedBy: Keys.self)
        let timescale = try container.decode(Int32.self, forKey: .timescale)
        guard timescale > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .timescale, in: container, debugDescription: "timescale must be positive")
        }
        self.init(value: try container.decode(Int64.self, forKey: .value), timescale: timescale)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(value, forKey: .value)
        try container.encode(timescale, forKey: .timescale)
    }
}
