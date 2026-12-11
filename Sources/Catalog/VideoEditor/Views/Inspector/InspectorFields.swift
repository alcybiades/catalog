import Foundation

/// What the inspector shows for the current selection.
enum InspectorSubject: Equatable {
    /// Nothing selected: the project's settings.
    case project
    /// One or more clips (shared fields show one value; differing ones show "—").
    case clips([String])
    case transition(String)

    init(selection: EditorSelection, project: Project) {
        let clips = selection.clips.filter { project.clip($0) != nil }.sorted()
        if !clips.isEmpty {
            self = .clips(clips)
        } else if let transition = selection.transitions.sorted().first(where: { project.transition($0) != nil }) {
            self = .transition(transition)
        } else {
            self = .project
        }
    }
}

/// One numeric clip property as the inspector edits it: its display units,
/// range and default, and how it reads from and writes to a `Clip`.
enum InspectorField: String, CaseIterable {
    case positionX, positionY, scale, rotation, opacity
    case cropLeft, cropTop, cropRight, cropBottom
    case fadeIn, fadeOut
    case volume

    var title: String {
        switch self {
        case .positionX: "X"
        case .positionY: "Y"
        case .scale: "Zoom"
        case .rotation: "Rotation"
        case .opacity: "Opacity"
        case .cropLeft: "Left"
        case .cropTop: "Top"
        case .cropRight: "Right"
        case .cropBottom: "Bottom"
        case .fadeIn: "Fade In"
        case .fadeOut: "Fade Out"
        case .volume: "Volume"
        }
    }

    var unit: String {
        switch self {
        case .positionX, .positionY: "px"
        case .scale: "×"
        case .rotation: "°"
        case .opacity, .cropLeft, .cropTop, .cropRight, .cropBottom: "%"
        case .fadeIn, .fadeOut: "fr"
        case .volume: "dB"
        }
    }

    /// Fields shown for video clips; audio clips show fades and volume.
    static let video: [InspectorField] = [.positionX, .positionY, .scale, .rotation, .opacity,
                                          .cropLeft, .cropTop, .cropRight, .cropBottom, .fadeIn, .fadeOut]
    static let audio: [InspectorField] = [.volume, .fadeIn, .fadeOut]

    /// Whether the value is a whole number (frames).
    var isInteger: Bool { self == .fadeIn || self == .fadeOut }

    /// Display value per point of horizontal drag.
    func scrubStep(settings: Settings) -> Double {
        switch self {
        case .positionX, .positionY: 1
        case .scale: 0.005
        case .rotation: 0.5
        case .opacity, .cropLeft, .cropTop, .cropRight, .cropBottom: 0.25
        case .fadeIn, .fadeOut: 0.25
        case .volume: 0.1
        }
    }

    /// The allowed display range for a clip.
    func range(for clip: Clip, settings: Settings) -> ClosedRange<Double> {
        switch self {
        case .positionX: -10 * Double(settings.width)...10 * Double(settings.width)
        case .positionY: -10 * Double(settings.height)...10 * Double(settings.height)
        case .scale: 0.01...100
        case .rotation: -3600...3600
        case .opacity: 0...100
        case .cropLeft: 0...max(0, 99.9 - clip.crop.right * 100)
        case .cropRight: 0...max(0, 99.9 - clip.crop.left * 100)
        case .cropTop: 0...max(0, 99.9 - clip.crop.bottom * 100)
        case .cropBottom: 0...max(0, 99.9 - clip.crop.top * 100)
        case .fadeIn: 0...Double(max(0, clip.duration - clip.fadeOut))
        case .fadeOut: 0...Double(max(0, clip.duration - clip.fadeIn))
        case .volume: -96...24
        }
    }

    var defaultValue: Double {
        switch self {
        case .scale: 1
        case .opacity: 100
        default: 0
        }
    }

    /// The clip's value in display units (pixels, percent, frames, dB).
    func value(of clip: Clip, settings: Settings) -> Double {
        switch self {
        case .positionX: clip.position.x * Double(settings.width)
        case .positionY: clip.position.y * Double(settings.height)
        case .scale: clip.scale
        case .rotation: clip.rotation
        case .opacity: clip.opacity * 100
        case .cropLeft: clip.crop.left * 100
        case .cropTop: clip.crop.top * 100
        case .cropRight: clip.crop.right * 100
        case .cropBottom: clip.crop.bottom * 100
        case .fadeIn: Double(clip.fadeIn)
        case .fadeOut: Double(clip.fadeOut)
        case .volume: clip.volume
        }
    }

    /// The properties that set this field to `value` (display units) on
    /// `clip`, clamped to its range; position and crop keep their other parts.
    func properties(setting value: Double, on clip: Clip, settings: Settings) -> ClipProperties {
        let range = range(for: clip, settings: settings)
        let v = min(max(value, range.lowerBound), range.upperBound)
        var properties = ClipProperties()
        switch self {
        case .positionX: properties.position = Offset(x: v / Double(max(1, settings.width)), y: clip.position.y)
        case .positionY: properties.position = Offset(x: clip.position.x, y: v / Double(max(1, settings.height)))
        case .scale: properties.scale = v
        case .rotation: properties.rotation = v
        case .opacity: properties.opacity = v / 100
        case .cropLeft: var crop = clip.crop; crop.left = v / 100; properties.crop = crop
        case .cropTop: var crop = clip.crop; crop.top = v / 100; properties.crop = crop
        case .cropRight: var crop = clip.crop; crop.right = v / 100; properties.crop = crop
        case .cropBottom: var crop = clip.crop; crop.bottom = v / 100; properties.crop = crop
        case .fadeIn: properties.fadeIn = Int(v.rounded())
        case .fadeOut: properties.fadeOut = Int(v.rounded())
        case .volume: properties.volume = v
        }
        return properties
    }

    /// The value every clip shares, or nil when they differ ("—").
    func sharedValue(of clips: [Clip], settings: Settings) -> Double? {
        guard let first = clips.first.map({ value(of: $0, settings: settings) }) else { return nil }
        return clips.allSatisfy({ abs(value(of: $0, settings: settings) - first) < 1e-9 }) ? first : nil
    }

    /// One command setting the field on every clip; nil if nothing changes.
    func command(setting value: Double, on clips: [Clip], settings: Settings) -> EditCommand? {
        let commands = clips.compactMap { clip -> EditCommand? in
            let properties = properties(setting: value, on: clip, settings: settings)
            var updated = clip
            if let p = properties.position { updated.position = p }
            if let s = properties.scale { updated.scale = s }
            if let r = properties.rotation { updated.rotation = r }
            if let o = properties.opacity { updated.opacity = o }
            if let c = properties.crop { updated.crop = c }
            if let f = properties.fadeIn { updated.fadeIn = f }
            if let f = properties.fadeOut { updated.fadeOut = f }
            if let v = properties.volume { updated.volume = v }
            return updated == clip ? nil : .setClip(id: clip.id, properties: properties)
        }
        guard !commands.isEmpty else { return nil }
        return commands.count == 1 ? commands[0] : .batch(commands: commands)
    }

    /// The text a field shows.
    func format(_ value: Double?) -> String {
        guard let value else { return "—" }
        switch self {
        case .fadeIn, .fadeOut: return String(Int(value.rounded()))
        case .scale: return String(format: "%.3f", value)
        case .positionX, .positionY: return String(format: "%.1f", value)
        case .volume: return String(format: "%.1f", value)
        default: return String(format: "%.1f", value)
        }
    }

    /// Reads typed text: a number, optionally with the unit.
    func parse(_ text: String) -> Double? {
        var trimmed = text.trimmingCharacters(in: .whitespaces)
        for suffix in [unit, "%", "px", "dB", "db", "°", "x", "×", "fr"] where trimmed.hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        return Double(trimmed.replacingOccurrences(of: ",", with: "."))
    }
}

/// What the inspector shows for the selected clips: which sections apply
/// and the shared values. Pure, so tests check it without a window.
struct ClipInspection: Equatable {
    var clips: [Clip]
    var videoClips: [Clip]
    var audioClips: [Clip]
    var fields: [InspectorField]
    var enabled: Bool?

    var hasVideo: Bool { !videoClips.isEmpty }
    var hasAudio: Bool { !audioClips.isEmpty }

    init(project: Project, ids: [String]) {
        var video: [Clip] = [], audio: [Clip] = []
        for id in ids {
            guard let address = project.address(ofClip: id) else { continue }
            if address.track.kind == .video { video.append(project[clip: address]) } else { audio.append(project[clip: address]) }
        }
        clips = video + audio
        videoClips = video
        audioClips = audio
        var fields: [InspectorField] = []
        if !video.isEmpty { fields += InspectorField.video.filter { $0 != .fadeIn && $0 != .fadeOut } }
        if !audio.isEmpty { fields.append(.volume) }
        fields += [.fadeIn, .fadeOut]
        self.fields = fields
        let states = Set(clips.map(\.enabled))
        enabled = states.count == 1 ? states.first : nil
    }

    /// The clips a field edits: transforms the video clips, volume the
    /// audio ones, fades all of them.
    func clips(for field: InspectorField) -> [Clip] {
        switch field {
        case .volume: audioClips
        case .fadeIn, .fadeOut: clips
        default: videoClips
        }
    }

    func value(_ field: InspectorField, settings: Settings) -> Double? { field.sharedValue(of: clips(for: field), settings: settings) }

    func command(_ field: InspectorField, value: Double, settings: Settings) -> EditCommand? {
        field.command(setting: value, on: clips(for: field), settings: settings)
    }
}

/// Project settings as the inspector edits them.
enum ProjectSettingsEdit {
    static let resolutions: [(name: String, width: Int, height: Int)] = [
        ("3840 × 2160 UHD", 3840, 2160), ("1920 × 1080 HD", 1920, 1080), ("1280 × 720 HD", 1280, 720),
        ("1080 × 1920 Vertical", 1080, 1920), ("1080 × 1080 Square", 1080, 1080),
    ]

    /// Whether changing to `fps` moves clips (it re-times every clip to keep it at the same seconds).
    static func retimesClips(_ project: Project, to fps: FrameRate) -> Bool {
        fps != project.settings.fps && project.duration > 0
    }

    static func command(width: Int? = nil, height: Int? = nil, fps: FrameRate? = nil, project: Project) -> EditCommand? {
        let s = project.settings
        let w = width.flatMap { $0 == s.width ? nil : $0 }
        let h = height.flatMap { $0 == s.height ? nil : $0 }
        let f = fps.flatMap { $0 == s.fps ? nil : $0 }
        guard w != nil || h != nil || f != nil else { return nil }
        return .setSettings(width: w, height: h, fps: f)
    }

    static func fpsName(_ fps: FrameRate) -> String {
        switch fps {
        case .fps23_976: "23.976"
        case .fps29_97: "29.97"
        case .fps59_94: "59.94"
        default: fps.description
        }
    }
}
