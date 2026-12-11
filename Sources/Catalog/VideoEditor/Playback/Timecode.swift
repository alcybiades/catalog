import Foundation

/// SMPTE-style timecode for timeline frames: `HH:MM:SS:FF`, non-drop, at the
/// project's nominal rate (29.97 counts 30 frames a second, as Resolve's
/// non-drop timecode does).
enum Timecode {
    /// Whole frames per timecode second: the rate rounded (30 for 29.97).
    static func nominal(_ fps: FrameRate) -> Int { max(1, Int(fps.framesPerSecond.rounded())) }
    static func base(_ fps: FrameRate) -> Int { nominal(fps) }

    /// A duration as Resolve's inspector shows it.
    static func duration(_ frames: Int, fps: FrameRate) -> String { string(frames, fps: fps) }

    /// Reads a typed duration: timecode as `frame(from:)` reads it, except
    /// that bare digits are a plain frame count. Nil for negative or bad text.
    static func parse(_ text: String, fps: FrameRate) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber) { return Int(trimmed) }
        guard let first = trimmed.first, first != "+", first != "-" else { return nil }
        return frame(from: trimmed, fps: fps)
    }

    /// `HH:MM:SS:FF` for a frame (negative frames get a leading minus).
    static func string(_ frame: Int, fps: FrameRate) -> String {
        let base = nominal(fps)
        let sign = frame < 0 ? "-" : ""
        let value = abs(frame)
        let frames = value % base
        let seconds = value / base
        return sign + String(format: "%02d:%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60, frames)
    }

    /// Reads typed timecode into a frame. Accepts `HH:MM:SS:FF` and shorter
    /// forms filled from the right (`SS:FF`, `MM:SS:FF`), with `:`, `;`, `.`
    /// or `,` between parts; bare digits as Resolve reads them, in pairs
    /// from the right (`1513` is 00:00:15:13); and `+N` / `-N` for frames
    /// relative to `relativeTo`. Parts may overflow (`00:00:00:45` is one
    /// second and 15 frames at 30). Nil for anything else.
    static func frame(from text: String, fps: FrameRate, relativeTo current: Int = 0) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let first = trimmed.first, first == "+" || first == "-" {
            let rest = String(trimmed.dropFirst())
            guard let offset = frame(from: rest, fps: fps) else { return nil }
            return first == "+" ? current + offset : current - offset
        }
        let separators = CharacterSet(charactersIn: ":;.,")
        var parts: [Int]
        if trimmed.rangeOfCharacter(from: separators) != nil {
            let pieces = trimmed.components(separatedBy: separators)
            guard pieces.count <= 4, pieces.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
            parts = pieces.compactMap { Int($0) }
            guard parts.count == pieces.count else { return nil }
        } else {
            guard trimmed.allSatisfy(\.isNumber), trimmed.count <= 8 else { return nil }
            // Pairs from the right: "1513" → 15 s 13 f; "5" → 5 frames.
            var digits = Substring(trimmed)
            parts = []
            while !digits.isEmpty {
                let pair = digits.suffix(2)
                parts.insert(Int(pair) ?? 0, at: 0)
                digits = digits.dropLast(pair.count)
            }
        }
        while parts.count < 4 { parts.insert(0, at: 0) }
        let base = nominal(fps)
        let (hours, minutes, seconds, frames) = (parts[0], parts[1], parts[2], parts[3])
        return ((hours * 60 + minutes) * 60 + seconds) * base + frames
    }
}
