import CoreGraphics
import Foundation

// Pure geometry for the timeline: time ↔ x, zoom, ruler ticks, track
// layout, culling and the tiling of filmstrips and waveforms. No AppKit, so
// the video tests check it without a window.

// MARK: - Time ↔ x

/// Maps timeline frames to x in the clip area (0 = its left edge).
struct TimelineScale: Equatable {
    /// Points per timeline frame.
    var pixelsPerFrame: Double
    /// The (fractional) frame at the clip area's left edge.
    var originFrame: Double

    init(pixelsPerFrame: Double, originFrame: Double = 0) {
        self.pixelsPerFrame = pixelsPerFrame
        self.originFrame = originFrame
    }

    func x(ofFrame frame: Double) -> Double { (frame - originFrame) * pixelsPerFrame }
    func x(ofFrame frame: Int) -> Double { x(ofFrame: Double(frame)) }
    func frame(atX x: Double) -> Double { originFrame + x / pixelsPerFrame }
    /// The frame boundary nearest `x`, never before the start.
    func nearestFrame(atX x: Double) -> Int { max(0, Int(frame(atX: x).rounded())) }
    /// The frame whose span contains `x` (what a click "on" a frame means).
    func frameContaining(x: Double) -> Int { max(0, Int(frame(atX: x).rounded(.down))) }
    /// Frames with any part inside a clip area `width` points wide.
    func visibleFrames(width: Double) -> Range<Int> {
        let lower = Int(originFrame.rounded(.down))
        let upper = Int((originFrame + width / pixelsPerFrame).rounded(.up))
        return lower..<max(lower, upper)
    }
    func width(ofFrames frames: Int) -> Double { Double(frames) * pixelsPerFrame }

    /// This scale zoomed to `pixelsPerFrame`, keeping the frame under `x` where it is.
    func zoomed(to newPixelsPerFrame: Double, aroundX x: Double) -> TimelineScale {
        let anchor = frame(atX: x)
        return TimelineScale(pixelsPerFrame: newPixelsPerFrame, originFrame: anchor - x / newPixelsPerFrame)
    }
}

/// How far the timeline zooms and scrolls.
enum TimelineZoom {
    /// The closest zoom: one frame this many points wide.
    static let maxPixelsPerFrame = 60.0
    /// A short project still fits at least this much time, so it doesn't fill the view at frame level.
    static let minimumFitSeconds = 10.0
    /// Empty room after the project's end when it's fitted.
    static let fitMargin = 0.04

    /// The zoom that shows the whole project in `width` points.
    static func fit(projectFrames: Int, fps: FrameRate, width: Double) -> Double {
        let frames = max(Double(projectFrames), minimumFitSeconds * fps.framesPerSecond)
        return max(1e-6, width) / (frames * (1 + fitMargin))
    }

    /// From the whole project down to individual frames.
    static func limits(projectFrames: Int, fps: FrameRate, width: Double) -> ClosedRange<Double> {
        let lower = min(fit(projectFrames: projectFrames, fps: fps, width: width), maxPixelsPerFrame)
        return lower...maxPixelsPerFrame
    }

    /// The furthest the left edge may scroll: half a view past the end.
    static func maxOrigin(projectFrames: Int, pixelsPerFrame: Double, width: Double) -> Double {
        let visible = width / pixelsPerFrame
        return max(0, Double(projectFrames) + visible * 0.5 - visible)
    }

    static func clampedOrigin(_ origin: Double, projectFrames: Int, pixelsPerFrame: Double, width: Double) -> Double {
        min(max(0, origin), maxOrigin(projectFrames: projectFrames, pixelsPerFrame: pixelsPerFrame, width: width))
    }

    /// `scale` zoomed by `factor` around `x`, its zoom and origin kept in range.
    static func zoom(_ scale: TimelineScale, by factor: Double, aroundX x: Double, projectFrames: Int, fps: FrameRate, width: Double) -> TimelineScale {
        let range = limits(projectFrames: projectFrames, fps: fps, width: width)
        let target = min(max(scale.pixelsPerFrame * factor, range.lowerBound), range.upperBound)
        var zoomed = scale.zoomed(to: target, aroundX: x)
        zoomed.originFrame = clampedOrigin(zoomed.originFrame, projectFrames: projectFrames, pixelsPerFrame: target, width: width)
        return zoomed
    }

    /// The ⌘+ / ⌘− step.
    static let stepFactor = 1.6
}

// MARK: - Timecode

enum Timecode {
    /// Whole frames per timecode second: 30 for 29.97 (non-drop-frame counting).
    static func base(_ fps: FrameRate) -> Int { max(1, Int(fps.framesPerSecond.rounded())) }

    /// `HH:MM:SS:FF`.
    static func string(_ frame: Int, fps: FrameRate) -> String {
        let base = base(fps)
        let sign = frame < 0 ? "-" : ""
        let frame = abs(frame)
        let frames = frame % base, seconds = frame / base
        return sign + String(format: "%02d:%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60, frames)
    }

    /// A duration as Resolve's inspector shows it.
    static func duration(_ frames: Int, fps: FrameRate) -> String { string(frames, fps: fps) }

    /// Reads `HH:MM:SS:FF`, `MM:SS:FF`, `SS:FF` or a plain frame count.
    static func parse(_ text: String, fps: FrameRate) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.count <= 4, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let values = parts.map { $0! }
        if values.count == 1 { return values[0] }
        let base = base(fps)
        var total = 0
        let multipliers = [base * 3600, base * 60, base, 1].suffix(values.count)
        for (value, multiplier) in zip(values, multipliers) { total += value * multiplier }
        return total
    }
}

// MARK: - Ruler

/// The ruler's tick spacing at one zoom: labelled ticks every `major`
/// frames, small ones every `minor`.
struct RulerTicks: Equatable {
    var major: Int
    var minor: Int

    /// Candidate spacings in frames, finest first: frames, then seconds,
    /// minutes and hours on timecode boundaries.
    static func candidates(fps: FrameRate) -> [Int] {
        let base = Timecode.base(fps)
        var result = [1, 2, 5, 10].filter { $0 < base }
        if base % 2 == 0, base / 2 > 10 { result.append(base / 2) }
        result += [1, 2, 5, 10, 15, 30].map { $0 * base }
        result += [1, 2, 5, 10, 15, 30].map { $0 * base * 60 }
        result += [1, 2, 4, 6, 12, 24].map { $0 * base * 3600 }
        return result
    }

    /// The finest spacing whose labels are at least `minLabelSpacing` points
    /// apart, and the finest subdivision of it whose ticks are at least
    /// `minTickSpacing` apart (frame ticks when zoomed in far enough).
    static func select(pixelsPerFrame: Double, fps: FrameRate, minLabelSpacing: Double = 100, minTickSpacing: Double = 7) -> RulerTicks {
        let candidates = candidates(fps: fps)
        let major = candidates.first { Double($0) * pixelsPerFrame >= minLabelSpacing } ?? candidates.last!
        let minor = candidates.first { $0 < major && major % $0 == 0 && Double($0) * pixelsPerFrame >= minTickSpacing } ?? major
        return RulerTicks(major: major, minor: minor)
    }

    /// Every tick in `frames`, with whether it carries a label.
    func ticks(in frames: Range<Int>) -> [(frame: Int, major: Bool)] {
        guard minor > 0, !frames.isEmpty else { return [] }
        var frame = (max(0, frames.lowerBound) + minor - 1) / minor * minor
        var result: [(Int, Bool)] = []
        while frame < frames.upperBound {
            result.append((frame, frame % major == 0))
            frame += minor
        }
        return result
    }
}

// MARK: - Track layout

/// Where each track sits vertically: video tracks stack upward from the
/// middle (V1 just above the divider) and audio tracks downward (A1 just
/// below it), as in Resolve, with a row at each end to add a track.
struct TrackLayout: Equatable {
    struct Row: Equatable {
        var kind: TrackKind
        var index: Int
        var id: String
        var y: CGFloat
        var height: CGFloat
        var maxY: CGFloat { y + height }
        var address: TrackAddress { TrackAddress(kind: kind, index: index) }
    }

    enum Zone: Equatable {
        case track(Row)
        /// Above the top video track: a drop here makes a new video track.
        case newVideoTrack
        /// Below the bottom audio track: a drop here makes a new audio track.
        case newAudioTrack
        case divider
    }

    static let addRowHeight: CGFloat = 24
    static let dividerHeight: CGFloat = 5
    static let minTrackHeight: CGFloat = 26
    static let maxTrackHeight: CGFloat = 200
    static let defaultVideoHeight: CGFloat = 58
    static let defaultAudioHeight: CGFloat = 46

    /// Top to bottom.
    private(set) var rows: [Row] = []
    private(set) var dividerY: CGFloat = 0
    private(set) var height: CGFloat = 0

    /// `video` and `audio` are (id, height) from V1 / A1 up.
    init(video: [(id: String, height: CGFloat)], audio: [(id: String, height: CGFloat)]) {
        var y = Self.addRowHeight
        for (index, track) in video.enumerated().reversed() {
            rows.append(Row(kind: .video, index: index, id: track.id, y: y, height: track.height))
            y += track.height
        }
        dividerY = y
        y += Self.dividerHeight
        for (index, track) in audio.enumerated() {
            rows.append(Row(kind: .audio, index: index, id: track.id, y: y, height: track.height))
            y += track.height
        }
        height = y + Self.addRowHeight
    }

    var firstAudioY: CGFloat { dividerY + Self.dividerHeight }
    var videoRows: [Row] { rows.filter { $0.kind == .video } }
    var audioRows: [Row] { rows.filter { $0.kind == .audio } }

    func row(id: String) -> Row? { rows.first { $0.id == id } }
    func row(_ address: TrackAddress) -> Row? { rows.first { $0.kind == address.kind && $0.index == address.index } }

    func row(atY y: CGFloat) -> Row? {
        rows.first { y >= $0.y && y < $0.maxY }
    }

    func zone(atY y: CGFloat) -> Zone {
        if let row = row(atY: y) { return .track(row) }
        if y < (rows.first?.y ?? dividerY) { return .newVideoTrack }
        if y >= (rows.last?.maxY ?? firstAudioY) { return .newAudioTrack }
        return .divider
    }

    /// Rows overlapping `ys` (content coordinates).
    func rows(in ys: Range<CGFloat>) -> [Row] {
        rows.filter { $0.maxY > ys.lowerBound && $0.y < ys.upperBound }
    }

    /// The row a drag that started on `from` reaches at `y`, staying on the
    /// same kind of track: how many tracks up (positive) it moved.
    func trackOffset(from: Row, toY y: CGFloat) -> Int {
        let sameKind = rows.filter { $0.kind == from.kind }
        guard let target = sameKind.min(by: { abs(($0.y + $0.height / 2) - y) < abs(($1.y + $1.height / 2) - y) }) else { return 0 }
        if let hit = sameKind.first(where: { y >= $0.y && y < $0.maxY }) { return hit.index - from.index }
        return target.index - from.index
    }
}

// MARK: - Culling

enum TimelineCulling {
    /// Indices of the clips with any frame inside `frames`. Clips are sorted
    /// and disjoint, so both their starts and ends are sorted: two binary searches.
    static func visibleRange(of clips: [Clip], in frames: Range<Int>) -> Range<Int> {
        // First clip ending after the lower bound.
        var low = 0, high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].end <= frames.lowerBound { low = mid + 1 } else { high = mid }
        }
        let first = low
        // First clip starting at or after the upper bound.
        high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].start < frames.upperBound { low = mid + 1 } else { high = mid }
        }
        return first..<max(first, low)
    }
}

// MARK: - Filmstrips and waveforms

/// Where a video clip's thumbnails go: one at the head, one at the tail,
/// and tiled between when the clip is wide enough.
enum FilmstripTiling {
    struct Slot: Equatable {
        /// From the clip's left edge, in points.
        var x: Double
        /// The frame shown: seconds into the clip.
        var offsetSeconds: Double
    }

    /// Slots for a clip `clipWidth` points wide holding `durationSeconds`,
    /// with thumbnails `thumbWidth` wide; only those meeting `visible`
    /// (clip-relative x) are returned.
    static func slots(clipWidth: Double, thumbWidth: Double, durationSeconds: Double, frameSeconds: Double,
                      visible: Range<Double>) -> [Slot] {
        guard thumbWidth > 1, clipWidth >= min(thumbWidth, 12) else { return [] }
        let secondsPerPoint = durationSeconds / clipWidth
        var slots: [Slot] = []
        func add(_ x: Double, _ seconds: Double) {
            guard x < visible.upperBound, x + thumbWidth > visible.lowerBound else { return }
            slots.append(Slot(x: x, offsetSeconds: min(max(0, seconds), max(0, durationSeconds - frameSeconds))))
        }
        add(0, 0)
        guard clipWidth > 1.15 * thumbWidth else { return slots }
        // The middle: whole thumbnails, each showing the frame at its left
        // edge, until the tail's (which may overlap the last one).
        var x = thumbWidth
        let tailX = clipWidth - thumbWidth
        // Skip to the visible part so a very long clip costs only what shows.
        if visible.lowerBound > x { x += ((visible.lowerBound - x) / thumbWidth).rounded(.down) * thumbWidth }
        while x < tailX, x < visible.upperBound {
            add(x, x * secondsPerPoint)
            x += thumbWidth
        }
        add(tailX, durationSeconds - frameSeconds)
        return slots
    }
}

/// Waveform tiles: each covers a fixed span of source time at one zoom
/// level (a power of two of points per second), so they are shared by every
/// clip of the same media, survive trims and scrolling, and are reused
/// across small zoom changes, drawn a little narrower or wider meanwhile.
enum WaveformTiling {
    /// Points per tile at its own level.
    static let tileWidth = 256.0

    /// The level for `pixelsPerSecond`: the next power of two up, so a tile
    /// is shown at between half and all of its drawn width (never blurred).
    static func level(forPixelsPerSecond pps: Double) -> Int {
        Int(log2(max(pps, 1e-3)).rounded(.up))
    }

    static func pixelsPerSecond(level: Int) -> Double { pow(2, Double(level)) }
    static func tileSeconds(level: Int) -> Double { tileWidth / pixelsPerSecond(level: level) }

    /// Tile indices covering source seconds `range`.
    static func tiles(covering range: Range<Double>, level: Int) -> Range<Int> {
        let span = tileSeconds(level: level)
        let first = Int((max(0, range.lowerBound) / span).rounded(.down))
        let last = Int((max(0, range.upperBound) / span).rounded(.up))
        return first..<max(first, last)
    }

    /// Peaks per tile: one per device pixel.
    static func buckets(backingScale: Double) -> Int { Int(tileWidth * max(1, backingScale)) }

    /// The source seconds a tile covers.
    static func range(ofTile index: Int, level: Int) -> Range<Double> {
        let span = tileSeconds(level: level)
        return Double(index) * span..<Double(index + 1) * span
    }

    /// Where a coarser level's tile holds the part of a finer tile: the tile
    /// index and the fraction of it (x, width) to show. For filling in while
    /// the finer tile loads.
    static func fallback(tile index: Int, level: Int, coarser: Int) -> (index: Int, x: Double, width: Double)? {
        guard coarser < level else { return nil }
        let ratio = tileSeconds(level: level) / tileSeconds(level: coarser)
        let start = Double(index) * ratio
        let coarseIndex = Int(start.rounded(.down))
        let x = start - Double(coarseIndex)
        guard x + ratio <= 1 + 1e-9 else { return nil }
        return (coarseIndex, x, ratio)
    }
}
