import Foundation

/// Writes a project as FCPXML 1.10, which Final Cut Pro (10.6 and later)
/// and DaVinci Resolve (18 and later) both import. Pure: the same project
/// and options always give the same bytes, and every time is exact (frames
/// at the project rate and source positions are rationals, never floats).
///
/// Mapping (FCPXML has a storyline, not tracks):
/// - V1 is the primary storyline: its clips at their frames, gaps between,
///   and a trailing gap to the project's end so every frame has something
///   to connect to.
/// - V2, V3… are connected clips on lanes 1, 2…, and A1, A2… on lanes −1,
///   −2…, each attached to the V1 clip or gap under its first frame, with
///   its offset in that parent's own (source) time. Clips joined by cross
///   dissolves become one connected storyline (`spine lane=…`), whose items
///   count from its own start, as Final Cut Pro writes them.
/// - A video clip and its linked audio become one clip (picture and sound)
///   when they match exactly (same media, frames, source, enabled state and
///   dissolves); otherwise a video-only clip (`srcEnable="video"`) and an
///   audio-only one.
/// - Cross dissolves are transitions (Cross Dissolve / Audio Crossfade);
///   dips to black become fades on either side; clip fades and opacity are
///   opacity keyframes (`adjust-blend`); volume and audio fades are
///   `adjust-volume` with fade handles; crop is a trim (`adjust-crop`);
///   position, scale and rotation are `adjust-transform`.
///
/// Anything changed or left out is listed in `Output.report`.
enum FCPXMLWriter {
    static let version = "1.10"
    static let fileExtension = "fcpxml"
    /// Final Cut Pro's built-in Cross Dissolve and Audio Crossfade.
    static let crossDissolveUID = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"
    static let audioCrossfadeUID = "FFAudioTransition"

    /// What the pure writer can't read from a `MediaRef`, probed by the
    /// caller (`ProHandoff.assetInfo`) when it can.
    struct AssetInfo: Equatable, Sendable {
        /// The media's first timecode (a camera file's 01:00:00:00, say), as
        /// seconds: FCPXML source times count from it.
        var timecodeStart: RationalTime?
        var audioChannels: Int?
        var audioRate: Int?

        init(timecodeStart: RationalTime? = nil, audioChannels: Int? = nil, audioRate: Int? = nil) {
            self.timecodeStart = timecodeStart
            self.audioChannels = audioChannels
            self.audioRate = audioRate
        }
    }

    struct Options: Sendable {
        var projectName = "Untitled"
        var eventName = "Catalog"
        /// Per media id.
        var assets: [String: AssetInfo] = [:]
        /// Per media id: where the file is now, when not at its pool path
        /// (media collected into a folder beside the export).
        var mediaURLs: [String: URL] = [:]

        init(projectName: String = "Untitled", eventName: String = "Catalog", assets: [String: AssetInfo] = [:], mediaURLs: [String: URL] = [:]) {
            self.projectName = projectName
            self.eventName = eventName
            self.assets = assets
            self.mediaURLs = mediaURLs
        }
    }

    struct Output: Sendable {
        var xml: String
        var report: InterchangeReport
    }

    static func write(_ project: Project, options: Options = Options()) -> Output {
        var builder = FCPXMLBuilder(project: project, options: options)
        return builder.build()
    }
}

// MARK: - XML

/// A minimal XML element: attributes keep their order, output is indented
/// four spaces a level (as Final Cut Pro writes it).
struct FCPXMLNode: Equatable {
    var name: String
    var attributes: [(String, String)] = []
    var children: [FCPXMLNode] = []

    init(_ name: String, _ attributes: [(String, String?)] = [], children: [FCPXMLNode] = []) {
        self.name = name
        self.attributes = attributes.compactMap { key, value in value.map { (key, $0) } }
        self.children = children
    }

    static func == (a: FCPXMLNode, b: FCPXMLNode) -> Bool {
        a.name == b.name && a.children == b.children && a.attributes.map { $0.0 + "=" + $0.1 } == b.attributes.map { $0.0 + "=" + $0.1 }
    }

    func render(into out: inout String, depth: Int) {
        let indent = String(repeating: "    ", count: depth)
        out += indent + "<" + name
        for (key, value) in attributes { out += " \(key)=\"\(Self.escape(value))\"" }
        if children.isEmpty {
            out += "/>\n"
            return
        }
        out += ">\n"
        for child in children { child.render(into: &out, depth: depth + 1) }
        out += indent + "</" + name + ">\n"
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\n": out += "&#10;"
            case "\t": out += "&#9;"
            default:
                // XML 1.0 forbids other control characters outright.
                if scalar.value < 0x20 { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// A plain decimal for an attribute: at most six places, no trailing zeros,
/// no exponent, no "-0".
func interchangeNumber(_ value: Double) -> String {
    guard value.isFinite else { return "0" }
    let rounded = (value * 1_000_000).rounded() / 1_000_000
    if rounded == 0 { return "0" }
    if rounded == rounded.rounded(), abs(rounded) < 1e15 { return String(Int64(rounded)) }
    var text = String(format: "%.6f", rounded)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text
}

// MARK: - Builder

private struct FCPXMLBuilder {
    let project: Project
    let options: FCPXMLWriter.Options
    let fps: FrameRate
    /// Times on the sequence's clock are written over this (n/30000s at 29.97).
    let timescale: Int64
    var report = InterchangeReport()

    private var resources: [FCPXMLNode] = []
    private var nextID = 1
    private var assetIDs: [String: String] = [:]
    private var formatIDs: [String: String] = [:]
    private var effectIDs: [String: String] = [:]
    private var sequenceFormatID = ""

    /// A timeline track and where it goes.
    struct Lane {
        let kind: TrackKind
        let index: Int
        let track: Track
        var label: String { (kind == .video ? "V" : "A") + "\(index + 1)" }
        /// V1 is the storyline (0); V2… above (1…); A1… below (−1…).
        var lane: Int { kind == .video ? index : -(index + 1) }
    }

    /// Video clip id → the linked audio clip written inside it.
    private var merged: [String: (clip: Clip, lane: Lane)] = [:]
    private var mergedAudio: Set<String> = []

    // Counts for the report.
    private var dipCount = 0
    private var fadeAndDip = 0
    private var videoFadeCount = 0
    private var unmergedLinks = 0
    private var offFrameStarts = 0
    private var otherRateClips: Set<String> = []
    private var cropWithoutSize = 0
    private var missingMedia = 0

    init(project: Project, options: FCPXMLWriter.Options) {
        self.project = project
        self.options = options
        fps = project.settings.fps
        timescale = Int64(project.settings.fps.num)
    }

    private var lanes: [Lane] {
        project.videoTracks.enumerated().map { Lane(kind: .video, index: $0.offset, track: $0.element) }
            + project.audioTracks.enumerated().map { Lane(kind: .audio, index: $0.offset, track: $0.element) }
    }

    // MARK: Build

    mutating func build() -> FCPXMLWriter.Output {
        sequenceFormatID = id()
        resources.append(FCPXMLNode("format", [
            ("id", sequenceFormatID), ("name", Self.formatName(width: project.settings.width, height: project.settings.height, rate: fps)),
            ("frameDuration", ExactTime(frames: 1, at: fps).fcpxml()),
            ("width", "\(project.settings.width)"), ("height", "\(project.settings.height)"),
        ]))
        for media in project.media { addAsset(media) }
        findMergedPairs()

        let spine = buildSpine()
        let duration = ExactTime(frames: project.duration, at: fps)
        let sequence = FCPXMLNode("sequence", [
            ("format", sequenceFormatID), ("duration", duration.fcpxml(timescale: timescale)),
            ("tcStart", "0s"), ("tcFormat", "NDF"), ("audioLayout", "stereo"), ("audioRate", audioRateName()),
        ], children: [spine])
        let root = FCPXMLNode("fcpxml", [("version", FCPXMLWriter.version)], children: [
            FCPXMLNode("resources", children: resources),
            FCPXMLNode("library", children: [
                FCPXMLNode("event", [("name", options.eventName)], children: [
                    FCPXMLNode("project", [("name", options.projectName)], children: [sequence]),
                ]),
            ]),
        ])
        summarise()
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n\n"
        root.render(into: &xml, depth: 0)
        return FCPXMLWriter.Output(xml: xml, report: report)
    }

    private mutating func id() -> String {
        defer { nextID += 1 }
        return "r\(nextID)"
    }

    // MARK: Resources

    /// Final Cut Pro's name for the common formats; others go by size and rate alone.
    static func formatName(width: Int, height: Int, rate: FrameRate) -> String? {
        let rates: [FrameRate: String] = [.fps23_976: "2398", .fps24: "24", .fps25: "25", .fps29_97: "2997", .fps30: "30",
                                          FrameRate(50): "50", .fps59_94: "5994", .fps60: "60"]
        guard let code = rates[rate] else { return nil }
        switch (width, height) {
        case (1280, 720): return "FFVideoFormat720p\(code)"
        case (1920, 1080): return "FFVideoFormat1080p\(code)"
        case (3840, 2160): return "FFVideoFormat3840x2160p\(code)"
        default: return nil
        }
    }

    /// 29.97, 23.976, 25… as people say them.
    static func rateText(_ rate: FrameRate) -> String {
        rate.den == 1 ? "\(rate.num)" : interchangeNumber((rate.framesPerSecond * 1000).rounded() / 1000)
    }

    /// The standard rate a media file plays at, if it has one.
    static func mediaRate(_ media: MediaRef) -> FrameRate? {
        guard media.kind == .video, media.hasVideo, media.fps > 0 else { return nil }
        return FrameRate.nearestStandard(to: media.fps)
    }

    private func assetStart(_ media: MediaRef) -> ExactTime {
        guard media.kind != .image, let start = options.assets[media.id]?.timecodeStart else { return .zero }
        return ExactTime(start)
    }

    private mutating func format(for media: MediaRef) -> String? {
        guard media.hasVideo else { return nil }
        let size = media.size
        if media.kind == .image {
            let key = "still \(size.width)x\(size.height)"
            if let existing = formatIDs[key] { return existing }
            let formatID = id()
            formatIDs[key] = formatID
            resources.append(FCPXMLNode("format", [("id", formatID), ("name", "FFVideoFormatRateUndefined"),
                                                ("width", size.width > 0 ? "\(size.width)" : nil), ("height", size.height > 0 ? "\(size.height)" : nil)]))
            return formatID
        }
        let rate = Self.mediaRate(media) ?? fps
        if size.width == project.settings.width, size.height == project.settings.height, rate == fps { return sequenceFormatID }
        let key = "\(size.width)x\(size.height)@\(rate)"
        if let existing = formatIDs[key] { return existing }
        let formatID = id()
        formatIDs[key] = formatID
        resources.append(FCPXMLNode("format", [
            ("id", formatID), ("name", Self.formatName(width: size.width, height: size.height, rate: rate)),
            ("frameDuration", ExactTime(frames: 1, at: rate).fcpxml()),
            ("width", size.width > 0 ? "\(size.width)" : nil), ("height", size.height > 0 ? "\(size.height)" : nil),
        ]))
        return formatID
    }

    private mutating func addAsset(_ media: MediaRef) {
        let formatID = format(for: media)
        let assetID = id()
        assetIDs[media.id] = assetID
        let info = options.assets[media.id] ?? FCPXMLWriter.AssetInfo()
        let start = assetStart(media)
        let url = options.mediaURLs[media.id] ?? URL(fileURLWithPath: media.path)
        resources.append(FCPXMLNode("asset", [
            ("id", assetID), ("name", Self.clipName(media)),
            ("start", start.fcpxml(timescale: timescale)), ("duration", assetDuration(media, start: start)),
            ("hasVideo", media.hasVideo ? "1" : nil), ("format", formatID), ("hasAudio", media.hasAudio ? "1" : nil),
            ("videoSources", media.hasVideo ? "1" : nil), ("audioSources", media.hasAudio ? "1" : nil),
            ("audioChannels", media.hasAudio ? info.audioChannels.map(String.init) : nil),
            ("audioRate", media.hasAudio ? info.audioRate.map(String.init) : nil),
        ], children: [FCPXMLNode("media-rep", [("kind", "original-media"), ("src", url.standardizedFileURL.absoluteString)])]))
    }

    /// The media's length on its own clock, at least as far as any clip uses it.
    private func assetDuration(_ media: MediaRef, start: ExactTime) -> String {
        if media.kind == .image { return "0s" }
        let probed: ExactTime
        if let rate = Self.mediaRate(media) {
            probed = ExactTime(frames: Int((media.duration * rate.framesPerSecond).rounded()), at: rate)
        } else {
            let rate = Int64(options.assets[media.id]?.audioRate ?? project.settings.sampleRate)
            probed = ExactTime(Int64((media.duration * Double(rate)).rounded()), max(rate, 1))
        }
        var longest = probed
        for lane in lanes {
            for clip in lane.track.clips where clip.mediaID == media.id {
                longest = max(longest, ExactTime(clip.sourceIn) + ExactTime(frames: clip.duration, at: fps))
            }
        }
        return longest.fcpxml(timescale: timescale)
    }

    private mutating func effect(name: String, uid: String) -> String {
        if let existing = effectIDs[uid] { return existing }
        let effectID = id()
        effectIDs[uid] = effectID
        resources.append(FCPXMLNode("effect", [("id", effectID), ("name", name), ("uid", uid)]))
        return effectID
    }

    static func clipName(_ media: MediaRef) -> String {
        let name = URL(fileURLWithPath: media.path).deletingPathExtension().lastPathComponent
        return name.isEmpty ? media.name : name
    }

    private mutating func audioRateName() -> String {
        let names = [32_000: "32k", 44_100: "44.1k", 48_000: "48k", 88_200: "88.2k", 96_000: "96k", 176_400: "176.4k", 192_000: "192k"]
        if let name = names[project.settings.sampleRate] { return name }
        report.add(.approximated, "The project's \(project.settings.sampleRate) Hz audio rate isn't one FCPXML names; the timeline is set to 48 kHz.")
        return "48k"
    }

    // MARK: Clips and links

    private func enabled(_ clip: Clip, _ lane: Lane) -> Bool {
        clip.enabled && !(lane.kind == .video && lane.track.hidden) && !(lane.kind == .audio && lane.track.muted)
    }

    private func transition(_ track: Track, kind: TransitionKind, left: String? = nil, right: String? = nil) -> Transition? {
        track.transitions.first { $0.kind == kind && (left == nil || $0.leftClip == left) && (right == nil || $0.rightClip == right) }
    }

    /// Pairs a video clip with its linked audio when one clip can carry both.
    private mutating func findMergedPairs() {
        var groups: [String: [(Clip, Lane)]] = [:]
        for lane in lanes {
            for clip in lane.track.clips {
                if let link = clip.linkID { groups[link, default: []].append((clip, lane)) }
            }
        }
        var pairs: [String: (clip: Clip, lane: Lane)] = [:]
        var linkedGroups = 0
        for (_, members) in groups {
            let videos = members.filter { $0.1.kind == .video }, audios = members.filter { $0.1.kind == .audio }
            guard !videos.isEmpty, !audios.isEmpty else { continue }
            linkedGroups += 1
            guard videos.count == 1, audios.count == 1 else { continue }
            let (video, videoLane) = videos[0], (audio, audioLane) = audios[0]
            guard video.mediaID == audio.mediaID, let media = project.media(video.mediaID), media.kind == .video, media.hasAudio,
                  video.start == audio.start, video.duration == audio.duration, video.sourceIn == audio.sourceIn,
                  enabled(video, videoLane) == enabled(audio, audioLane) else { continue }
            pairs[video.id] = (audio, audioLane)
        }
        // Dissolves must match too: one transition element carries both, so
        // the clips across each dissolve must be merged pairs themselves.
        var changed = true
        while changed {
            changed = false
            for (videoID, audio) in pairs {
                guard let videoLane = lanes.first(where: { $0.kind == .video && $0.track.clips.contains { $0.id == videoID } }) else { continue }
                var ok = true
                for head in [true, false] {
                    let videoSide = head ? transition(videoLane.track, kind: .crossDissolve, right: videoID)
                        : transition(videoLane.track, kind: .crossDissolve, left: videoID)
                    let audioSide = head ? transition(audio.lane.track, kind: .crossDissolve, right: audio.clip.id)
                        : transition(audio.lane.track, kind: .crossDissolve, left: audio.clip.id)
                    switch (videoSide, audioSide) {
                    case (nil, nil): continue
                    case let (v?, a?):
                        let videoOther = head ? v.leftClip : v.rightClip, audioOther = head ? a.leftClip : a.rightClip
                        if v.duration != a.duration || pairs[videoOther]?.clip.id != audioOther { ok = false }
                    default: ok = false
                    }
                }
                if !ok { pairs[videoID] = nil; changed = true }
            }
        }
        merged = pairs
        mergedAudio = Set(pairs.values.map(\.clip.id))
        unmergedLinks = linkedGroups - pairs.count
    }

    /// Where a clip starts on its own clock (the media's source time).
    private func localStart(_ clip: Clip, _ media: MediaRef) -> ExactTime {
        media.kind == .image ? .zero : assetStart(media) + ExactTime(clip.sourceIn)
    }

    private func frames(_ count: Int) -> ExactTime { ExactTime(frames: count, at: fps) }

    /// A clip as an `asset-clip` (or `video`, for a still), with `offset` on
    /// its container's clock. Nil if its media is gone from the pool.
    private mutating func clipNode(_ clip: Clip, _ lane: Lane, offset: ExactTime, laneNumber: Int?) -> FCPXMLNode? {
        guard let media = project.media(clip.mediaID), let assetID = assetIDs[media.id] else {
            missingMedia += 1
            return nil
        }
        let audio = lane.kind == .video ? merged[clip.id] : (clip, lane)
        let still = media.kind == .image
        var srcEnable: String?
        if lane.kind == .video, media.hasAudio, !still, audio == nil { srcEnable = "video" }
        if lane.kind == .audio, media.hasVideo { srcEnable = "audio" }
        let start = localStart(clip, media)
        var node = FCPXMLNode(still ? "video" : "asset-clip", [
            ("ref", assetID), ("lane", laneNumber.map(String.init)), ("offset", offset.fcpxml(timescale: timescale)),
            ("name", Self.clipName(media)), ("start", start.fcpxml(timescale: timescale)),
            ("duration", frames(clip.duration).fcpxml(timescale: timescale)),
            ("enabled", enabled(clip, lane) ? nil : "0"), ("srcEnable", srcEnable),
        ])
        if !start.isOnFrame(of: Self.mediaRate(media) ?? fps), media.kind == .video { offFrameStarts += 1 }
        if let rate = Self.mediaRate(media), rate != fps { otherRateClips.insert(Self.rateText(rate)) }
        if lane.kind == .video { node.children += videoAdjustments(clip, lane, media: media, localStart: start) }
        if let audio, !still { node.children += audioAdjustments(audio.clip, audio.lane) }
        return node
    }

    private mutating func videoAdjustments(_ clip: Clip, _ lane: Lane, media: MediaRef, localStart: ExactTime) -> [FCPXMLNode] {
        var nodes: [FCPXMLNode] = []
        if clip.crop != .none {
            if media.size.width > 0, media.size.height > 0 {
                // Trim values are percentages of the source frame's height.
                let aspect = Double(media.size.width) / Double(media.size.height)
                nodes.append(FCPXMLNode("adjust-crop", [("mode", "trim")], children: [FCPXMLNode("trim-rect", [
                    ("left", interchangeNumber(clip.crop.left * aspect * 100)), ("top", interchangeNumber(clip.crop.top * 100)),
                    ("right", interchangeNumber(clip.crop.right * aspect * 100)), ("bottom", interchangeNumber(clip.crop.bottom * 100)),
                ])]))
            } else {
                cropWithoutSize += 1
            }
        }
        if clip.position != .zero || clip.scale != 1 || clip.rotation != 0 {
            // Position is a percentage of the frame's height, y up; rotation is
            // counter-clockwise. Scale 1 fits the frame in both editors.
            let aspect = Double(project.settings.width) / Double(max(project.settings.height, 1))
            let x = interchangeNumber(clip.position.x * aspect * 100), y = interchangeNumber(-clip.position.y * 100)
            nodes.append(FCPXMLNode("adjust-transform", [
                ("position", clip.position == .zero ? nil : "\(x) \(y)"),
                ("scale", clip.scale == 1 ? nil : "\(interchangeNumber(clip.scale)) \(interchangeNumber(clip.scale))"),
                ("rotation", clip.rotation == 0 ? nil : interchangeNumber(-clip.rotation)),
            ]))
        }
        let dipIn = transition(lane.track, kind: .dipToBlack, right: clip.id)
        let dipOut = transition(lane.track, kind: .dipToBlack, left: clip.id)
        dipCount += (dipIn == nil ? 0 : 1) + (dipOut == nil ? 0 : 1)
        let envelope = Envelope(clip: clip, frames: clip.range, kind: .video, head: dipIn, tail: dipOut)
        if envelope.ramps.isEmpty {
            if clip.opacity != 1 { nodes.append(FCPXMLNode("adjust-blend", [("amount", interchangeNumber(clip.opacity))])) }
        } else {
            if clip.fadeIn > 0 || clip.fadeOut > 0 { videoFadeCount += 1 }
            var points = Set([clip.start, clip.end])
            for ramp in envelope.ramps { points.formUnion([ramp.start, ramp.end].map { min(max($0, clip.start), clip.end) }) }
            let keyframes = points.sorted().map { frame in
                FCPXMLNode("keyframe", [("time", (localStart + frames(frame - clip.start)).fcpxml(timescale: timescale)),
                                     ("value", interchangeNumber(envelope.value(at: frame))), ("curve", "linear")])
            }
            nodes.append(FCPXMLNode("adjust-blend", [("amount", interchangeNumber(clip.opacity))], children: [
                FCPXMLNode("param", [("name", "amount")], children: [FCPXMLNode("keyframeAnimation", children: keyframes)]),
            ]))
        }
        return nodes
    }

    private mutating func audioAdjustments(_ clip: Clip, _ lane: Lane) -> [FCPXMLNode] {
        var fadeIn = clip.fadeIn, fadeOut = clip.fadeOut
        if lane.kind == .audio {
            if let dip = transition(lane.track, kind: .dipToBlack, right: clip.id) {
                dipCount += 1
                if fadeIn > 0, fadeIn != dip.framesAfterCut { fadeAndDip += 1 }
                fadeIn = max(fadeIn, dip.framesAfterCut)
            }
            if let dip = transition(lane.track, kind: .dipToBlack, left: clip.id) {
                dipCount += 1
                if fadeOut > 0, fadeOut != dip.framesBeforeCut { fadeAndDip += 1 }
                fadeOut = max(fadeOut, dip.framesBeforeCut)
            }
        }
        guard clip.volume != 0 || fadeIn > 0 || fadeOut > 0 else { return [] }
        var fades: [FCPXMLNode] = []
        if fadeIn > 0 { fades.append(FCPXMLNode("fadeIn", [("type", "linear"), ("duration", frames(fadeIn).fcpxml(timescale: timescale))])) }
        if fadeOut > 0 { fades.append(FCPXMLNode("fadeOut", [("type", "linear"), ("duration", frames(fadeOut).fcpxml(timescale: timescale))])) }
        return [FCPXMLNode("adjust-volume", [("amount", clip.volume == 0 ? nil : interchangeNumber(clip.volume) + "dB")],
                        children: fades.isEmpty ? [] : [FCPXMLNode("param", [("name", "amount")], children: fades)])]
    }

    private mutating func transitionNode(_ transition: Transition, offset: ExactTime, video: Bool, audio: Bool) -> FCPXMLNode {
        var children: [FCPXMLNode] = []
        if video {
            children.append(FCPXMLNode("filter-video", [("ref", effect(name: "Cross Dissolve", uid: FCPXMLWriter.crossDissolveUID)), ("name", "Cross Dissolve")]))
        }
        if audio {
            children.append(FCPXMLNode("filter-audio", [("ref", effect(name: "Audio Crossfade", uid: FCPXMLWriter.audioCrossfadeUID)), ("name", "Audio Crossfade")]))
        }
        return FCPXMLNode("transition", [("name", video ? "Cross Dissolve" : "Audio Crossfade"), ("offset", offset.fcpxml(timescale: timescale)),
                                      ("duration", frames(transition.duration).fcpxml(timescale: timescale))], children: children)
    }

    /// Whether a dissolve's picture side also carries sound (merged clips).
    private func dissolveCarriesAudio(_ transition: Transition, _ lane: Lane) -> Bool {
        lane.kind == .audio || (merged[transition.leftClip] != nil && merged[transition.rightClip] != nil)
    }

    private func dissolveCarriesVideo(_ transition: Transition, _ lane: Lane) -> Bool { lane.kind == .video }

    /// A track's clips (less audio merged into video clips) as runs joined by cross dissolves.
    private func runs(_ lane: Lane) -> [[Clip]] {
        var runs: [[Clip]] = []
        for clip in lane.track.clips where !mergedAudio.contains(clip.id) {
            if let last = runs.last?.last, transition(lane.track, kind: .crossDissolve, left: last.id, right: clip.id) != nil {
                runs[runs.count - 1].append(clip)
            } else {
                runs.append([clip])
            }
        }
        return runs
    }

    // MARK: Storylines

    /// A primary-storyline element that connected items can attach to.
    private struct Anchor {
        let frames: Range<Int>
        /// The element's own clock at its first frame.
        let localStart: ExactTime
        var node: FCPXMLNode
        var attached: [(frame: Int, order: Int, node: FCPXMLNode)] = []
    }

    private mutating func buildSpine() -> FCPXMLNode {
        // The primary storyline: V1, with gaps, then out to the project's end.
        var items: [Either] = []
        var anchors: [Anchor] = []
        var cursor = 0
        let fps = self.fps, timescale = self.timescale
        func gap(_ range: Range<Int>) -> Anchor {
            let start = ExactTime(frames: range.lowerBound, at: fps)
            return Anchor(frames: range, localStart: start, node: FCPXMLNode("gap", [
                ("name", "Gap"), ("offset", start.fcpxml(timescale: timescale)), ("start", start.fcpxml(timescale: timescale)),
                ("duration", ExactTime(frames: range.count, at: fps).fcpxml(timescale: timescale)),
            ]))
        }
        if let v1 = lanes.first(where: { $0.kind == .video && $0.index == 0 }) {
            var previous: Clip?
            for clip in v1.track.clips where clip.end > clip.start {
                if clip.start > cursor { anchors.append(gap(cursor..<clip.start)); items.append(.anchor(anchors.count - 1)) }
                if let previous, let dissolve = transition(v1.track, kind: .crossDissolve, left: previous.id, right: clip.id) {
                    items.append(.node(transitionNode(dissolve, offset: frames(clip.start - dissolve.framesBeforeCut),
                                                      video: true, audio: dissolveCarriesAudio(dissolve, v1))))
                }
                let offset = frames(clip.start)
                if let node = clipNode(clip, v1, offset: offset, laneNumber: nil), let media = project.media(clip.mediaID) {
                    anchors.append(Anchor(frames: clip.range, localStart: localStart(clip, media), node: node))
                } else {
                    anchors.append(gap(clip.range))
                }
                items.append(.anchor(anchors.count - 1))
                cursor = clip.end
                previous = clip
            }
        }
        if cursor < project.duration { anchors.append(gap(cursor..<project.duration)); items.append(.anchor(anchors.count - 1)) }

        // Everything else connects to the storyline element under its first frame.
        for (order, lane) in lanes.enumerated() where !(lane.kind == .video && lane.index == 0) {
            for run in runs(lane) {
                guard let first = run.first,
                      let index = anchors.firstIndex(where: { $0.frames.contains(first.start) }) else { continue }
                let anchor = anchors[index]
                let offset = anchor.localStart + frames(first.start - anchor.frames.lowerBound)
                let node: FCPXMLNode?
                if run.count == 1 {
                    node = clipNode(first, lane, offset: offset, laneNumber: lane.lane)
                } else {
                    // A connected storyline: its items count from its own start.
                    var children: [FCPXMLNode] = []
                    for (position, clip) in run.enumerated() {
                        if position > 0, let dissolve = transition(lane.track, kind: .crossDissolve, left: run[position - 1].id, right: clip.id) {
                            children.append(transitionNode(dissolve, offset: frames(clip.start - dissolve.framesBeforeCut - first.start),
                                                           video: dissolveCarriesVideo(dissolve, lane), audio: dissolveCarriesAudio(dissolve, lane)))
                        }
                        if let clipNode = clipNode(clip, lane, offset: frames(clip.start - first.start), laneNumber: nil) {
                            children.append(clipNode)
                        } else {
                            children.append(FCPXMLNode("gap", [("name", "Gap"), ("offset", frames(clip.start - first.start).fcpxml(timescale: timescale)),
                                                            ("duration", frames(clip.duration).fcpxml(timescale: timescale))]))
                        }
                    }
                    node = FCPXMLNode("spine", [("lane", "\(lane.lane)"), ("offset", offset.fcpxml(timescale: timescale))], children: children)
                }
                if let node { anchors[index].attached.append((first.start, order, node)) }
            }
        }

        var spine = FCPXMLNode("spine")
        for item in items {
            switch item {
            case .node(let node): spine.children.append(node)
            case .anchor(let index):
                var node = anchors[index].node
                node.children += anchors[index].attached.sorted { ($0.frame, $0.order) < ($1.frame, $1.order) }.map(\.node)
                spine.children.append(node)
            }
        }
        return spine
    }

    private enum Either {
        case node(FCPXMLNode)
        case anchor(Int)
    }

    // MARK: Report

    private mutating func summarise() {
        let tracks = lanes
        let defaultNames = tracks.filter { $0.track.name != $0.label && !$0.track.name.isEmpty }
        if !defaultNames.isEmpty {
            report.add(.dropped, "Track names (\(defaultNames.map { "\($0.label) “\($0.track.name)”" }.joined(separator: ", "))) aren't part of FCPXML; Final Cut Pro has no tracks and Resolve numbers them.")
        }
        let locked = tracks.filter(\.track.locked)
        if !locked.isEmpty { report.add(.dropped, "Track locks (\(locked.map(\.label).joined(separator: ", "))) aren't part of FCPXML.") }
        for lane in tracks where (lane.kind == .video && lane.track.hidden) || (lane.kind == .audio && lane.track.muted) {
            guard !lane.track.clips.isEmpty else { continue }
            report.add(.approximated, "\(lane.kind == .video ? "Hidden" : "Muted") track \(lane.label): \(countNoun(lane.track.clips.count, "clip")) written disabled.")
        }
        if dipCount > 0 {
            report.add(.approximated, "Dip to black: \(countNoun(dipCount, "clip edge")) written as fades (opacity keyframes for picture, fade handles for sound), since FCPXML has no shared dip transition.")
        }
        if fadeAndDip > 0 {
            report.add(.approximated, "\(countNoun(fadeAndDip, "audio fade")) next to a dip to black kept only the longer of the two.")
        }
        if videoFadeCount > 0 {
            report.add(.note, "Video fades on \(countNoun(videoFadeCount, "clip")) are written as opacity keyframes (FCPXML has fade handles for sound only).")
        }
        if unmergedLinks > 0 {
            report.add(.approximated, "\(countNoun(unmergedLinks, "linked video/audio group")) can't be one clip (their timing, links or dissolves differ), so picture and sound are written as separate clips and won't be linked in the other app.")
        }
        if !otherRateClips.isEmpty {
            report.add(.note, "Some media runs at another frame rate (\(otherRateClips.sorted().joined(separator: ", ")) fps) than the project (\(Self.rateText(fps))); it plays at normal speed, as in Catalog.")
        }
        if offFrameStarts > 0 {
            report.add(.note, "\(countNoun(offFrameStarts, "clip")) start between two of their media's frames; the other app may snap them to the nearest frame.")
        }
        if cropWithoutSize > 0 {
            report.add(.dropped, "Crop on \(countNoun(cropWithoutSize, "clip")) whose media size is unknown.")
        }
        if missingMedia > 0 {
            report.add(.dropped, "\(countNoun(missingMedia, "clip")) refer to media that isn't in the pool; written as gaps or left out.")
        }
        let connected = tracks.filter { !($0.kind == .video && $0.index == 0) && !runs($0).isEmpty }
        if !connected.isEmpty {
            report.add(.note, "V1 is the primary storyline; the other tracks (\(connected.map(\.label).joined(separator: ", "))) are connected clips, lane n for Vn+1 and lane −n for An. Resolve lays them out as tracks; Final Cut Pro shows them as connected clips.")
        }
    }
}
