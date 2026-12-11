import CoreGraphics
import Foundation

/// The timeline's and inspector's pure logic, without a window.
@MainActor
func runTimelineTests() {
    print("— Timeline")
    timeMappingTests()
    rulerTests()
    trackLayoutTests()
    cullingTests()
    tilingTests()
    snappingTests()
    hitTestingTests()
    gestureTests()
    inspectorTests()
}

@MainActor
private func timeMappingTests() {
    let scale = TimelineScale(pixelsPerFrame: 4, originFrame: 100)
    check("x of a frame is its distance from the origin times the zoom", scale.x(ofFrame: 110) == 40 && scale.x(ofFrame: 100) == 0)
    check("frame at x inverts x of frame", scale.frame(atX: 40) == 110 && scale.nearestFrame(atX: 41) == 110 && scale.nearestFrame(atX: 43) == 111)
    check("a click lands in the frame whose span holds it", scale.frameContaining(x: 7.9) == 101)
    check("frames never go below zero", TimelineScale(pixelsPerFrame: 1, originFrame: 0).nearestFrame(atX: -50) == 0)
    check("visible frames cover the width", scale.visibleFrames(width: 100) == 100..<125)

    // Zoom around a point keeps the frame under it in place.
    let zoomed = scale.zoomed(to: 16, aroundX: 60)
    check("zooming keeps the frame under the pointer", abs(zoomed.frame(atX: 60) - scale.frame(atX: 60)) < 1e-9 && zoomed.pixelsPerFrame == 16)
    let fps = FrameRate.fps30
    let limited = TimelineZoom.zoom(scale, by: 1000, aroundX: 60, projectFrames: 9000, fps: fps, width: 1000)
    check("zoom stops at frame level", limited.pixelsPerFrame == TimelineZoom.maxPixelsPerFrame)
    let out = TimelineZoom.zoom(scale, by: 0.0001, aroundX: 60, projectFrames: 9000, fps: fps, width: 1000)
    let fit = TimelineZoom.fit(projectFrames: 9000, fps: fps, width: 1000)
    check("zoom out stops at the whole project", abs(out.pixelsPerFrame - fit) < 1e-12 && out.originFrame == 0)
    check("the whole project fits at the fit zoom", Double(9000) * fit <= 1000 && Double(9000) * fit > 950)
    check("a short project fits at least ten seconds", abs(TimelineZoom.fit(projectFrames: 30, fps: fps, width: 1000) * 300 * 1.04 - 1000) < 1e-6)
    check("scrolling stops half a view past the end",
          TimelineZoom.clampedOrigin(1e9, projectFrames: 9000, pixelsPerFrame: 1, width: 1000) == 8500
          && TimelineZoom.clampedOrigin(-10, projectFrames: 9000, pixelsPerFrame: 1, width: 1000) == 0)

    check("timecode is HH:MM:SS:FF", Timecode.string(30 * 3661 + 7, fps: fps) == "01:01:01:07")
    check("NTSC rates count 30 per timecode second", Timecode.string(30, fps: .fps29_97) == "00:00:01:00")
    check("timecode parses full and short forms and frame counts",
          Timecode.parse("00:00:01:05", fps: fps) == 35 && Timecode.parse("2:10", fps: fps) == 70 && Timecode.parse("48", fps: fps) == 48
          && Timecode.parse("1:x", fps: fps) == nil)
}

@MainActor
private func rulerTests() {
    let fps = FrameRate.fps30
    let close = RulerTicks.select(pixelsPerFrame: 40, fps: fps)
    check("zoomed in, the ruler labels every few frames with frame ticks", close.major <= 5 && close.minor == 1, "\(close)")
    let medium = RulerTicks.select(pixelsPerFrame: 2, fps: fps)
    check("at medium zoom, labels land on whole seconds", medium.major % 30 == 0 && Double(medium.major) * 2 >= 100 && medium.minor < medium.major, "\(medium)")
    let far = RulerTicks.select(pixelsPerFrame: 0.01, fps: fps)
    check("zoomed out, labels land on whole minutes", far.major % 1800 == 0 && Double(far.major) * 0.01 >= 100, "\(far)")
    check("minor ticks divide major ones", [close, medium, far].allSatisfy { $0.major % $0.minor == 0 })
    let ticks = RulerTicks(major: 30, minor: 10).ticks(in: 25..<95)
    check("ticks list each minor step and mark majors", ticks.map(\.frame) == [30, 40, 50, 60, 70, 80, 90] && ticks.filter(\.major).map(\.frame) == [30, 60, 90])
    check("24 fps uses half-second steps", RulerTicks.candidates(fps: .fps24).contains(12))
}

@MainActor
private func trackLayoutTests() {
    let layout = TrackLayout(video: [("V1", 50), ("V2", 40)], audio: [("A1", 30), ("A2", 20)])
    let order = layout.rows.map(\.id)
    check("video stacks upward and audio downward from the divider", order == ["V2", "V1", "A1", "A2"])
    let v1 = layout.row(id: "V1")!, a1 = layout.row(id: "A1")!
    check("V1 sits just above the divider and A1 just below", v1.maxY == layout.dividerY && a1.y == layout.dividerY + TrackLayout.dividerHeight)
    check("an add row tops and tails the tracks", layout.rows[0].y == TrackLayout.addRowHeight
          && layout.height == layout.rows.last!.maxY + TrackLayout.addRowHeight)
    check("zones: above video makes a video track, below audio an audio track",
          layout.zone(atY: 3) == .newVideoTrack && layout.zone(atY: layout.height - 3) == .newAudioTrack
          && layout.zone(atY: layout.dividerY + 1) == .divider && layout.zone(atY: v1.y + 1) == .track(v1))
    check("dragging up one row moves up one track", layout.trackOffset(from: v1, toY: layout.row(id: "V2")!.y + 5) == 1
          && layout.trackOffset(from: v1, toY: a1.y + 5) == 0)
    check("rows in a scrolled range", layout.rows(in: v1.y..<(v1.y + 1)).map(\.id) == ["V1"])
}

@MainActor
private func cullingTests() {
    let clips = (0..<1000).map { Clip(id: "c\($0)", mediaID: "m", start: $0 * 10, duration: 8) }
    check("culling finds the clips meeting a range", TimelineCulling.visibleRange(of: clips, in: 95..<125) == 9..<13)
    check("a range in a gap finds none", TimelineCulling.visibleRange(of: clips, in: 8..<10).isEmpty)
    check("culling past the end is empty", TimelineCulling.visibleRange(of: clips, in: 20000..<20010).isEmpty)
    check("culling an empty track is empty", TimelineCulling.visibleRange(of: [], in: 0..<100).isEmpty)
}

@MainActor
private func tilingTests() {
    // Waveform buckets: a level per power of two, never drawn wider than made.
    let level = WaveformTiling.level(forPixelsPerSecond: 100)
    check("a waveform level is the next power of two up", WaveformTiling.pixelsPerSecond(level: level) == 128)
    check("exact powers keep their level", WaveformTiling.level(forPixelsPerSecond: 64) == 6)
    check("one bucket per device pixel", WaveformTiling.buckets(backingScale: 2) == 512)
    check("tiles cover a source range", WaveformTiling.tiles(covering: 1.0..<5.0, level: 7) == 0..<3)
    let fallback = WaveformTiling.fallback(tile: 3, level: 7, coarser: 6)
    check("a coarser tile stands in for a finer one", fallback?.index == 1 && fallback?.x == 0.5 && fallback?.width == 0.5)

    // Filmstrip: head and tail, tiled between.
    let narrow = FilmstripTiling.slots(clipWidth: 60, thumbWidth: 80, durationSeconds: 1, frameSeconds: 1 / 30.0, visible: 0..<60)
    check("a narrow clip shows its head", narrow.map(\.x) == [0])
    let wide = FilmstripTiling.slots(clipWidth: 400, thumbWidth: 80, durationSeconds: 10, frameSeconds: 1 / 30.0, visible: 0..<400)
    check("a wide clip tiles from head to tail", wide.map(\.x) == [0, 80, 160, 240, 320] && wide.last!.offsetSeconds > 9.9)
    let partial = FilmstripTiling.slots(clipWidth: 100_000, thumbWidth: 80, durationSeconds: 1000, frameSeconds: 1 / 30.0, visible: 50_000..<50_200)
    check("a long clip only lays out its visible thumbnails", partial.count <= 5 && partial.allSatisfy { $0.x + 80 > 50_000 && $0.x < 50_200 })
}

@MainActor
private func snappingTests() {
    var project = testProject(media: [tenSeconds])
    project.videoTracks[0].clips = [Clip(id: "a", mediaID: "m10", start: 0, duration: 60), Clip(id: "b", mediaID: "m10", start: 100, duration: 50)]
    let snapper = Snapper(project: project, playhead: 203, excluding: ["b"])
    check("targets are the project start, the playhead and other clips' edges",
          snapper.targets.map(\.frame) == [0, 60, 203] && snapper.targets.last?.kind == .playhead)
    check("an edge within the threshold snaps", snapper.snap(57, threshold: 4)?.frame == 60)
    check("beyond the threshold nothing snaps", snapper.snap(50, threshold: 4) == nil)
    let priority = Snapper(targets: [SnapTarget(frame: 100, kind: .clipEdge), SnapTarget(frame: 104, kind: .playhead)])
    check("the playhead wins over a slightly nearer edge", priority.snap(101.8, threshold: 5)?.kind == .playhead)
    check("a much nearer edge wins over the playhead", priority.snap(100.5, threshold: 5)?.kind == .clipEdge)
    let shared = Snapper(targets: [SnapTarget(frame: 50, kind: .clipEdge), SnapTarget(frame: 50, kind: .playhead)])
    check("one target per frame, the higher priority kept", shared.targets == [SnapTarget(frame: 50, kind: .playhead)])
    let moving = snapper.snap(edges: [57, 107], threshold: 4)
    check("a dragged clip snaps by whichever edge is nearest", moving?.delta == 3 && moving?.target.frame == 60)
    let tail = snapper.snap(edges: [140, 201], threshold: 4)
    check("its tail can snap to the playhead", tail?.delta == 2 && tail?.target.kind == .playhead)
}

@MainActor
private func hitTestingTests() {
    let rect = CGRect(x: 100, y: 10, width: 200, height: 50)
    check("the middle of a clip is its body", TimelineHitTesting.clipZone(at: CGPoint(x: 200, y: 40), rect: rect, fadeIn: 0, fadeOut: 0) == .body)
    check("its left edge trims the head", TimelineHitTesting.clipZone(at: CGPoint(x: 102, y: 40), rect: rect, fadeIn: 0, fadeOut: 0) == .headTrim)
    check("its right edge trims the tail", TimelineHitTesting.clipZone(at: CGPoint(x: 298, y: 40), rect: rect, fadeIn: 0, fadeOut: 0) == .tailTrim)
    check("outside misses", TimelineHitTesting.clipZone(at: CGPoint(x: 99, y: 40), rect: rect, fadeIn: 0, fadeOut: 0) == nil)
    check("the fade-in handle sits at the top, at the fade's end",
          TimelineHitTesting.clipZone(at: CGPoint(x: 130, y: 14), rect: rect, fadeIn: 30, fadeOut: 0) == .fadeIn)
    check("the fade-out handle mirrors it", TimelineHitTesting.clipZone(at: CGPoint(x: 290, y: 13), rect: rect, fadeIn: 0, fadeOut: 10) == .fadeOut)
    check("below the handles the edge still trims", TimelineHitTesting.clipZone(at: CGPoint(x: 103, y: 50), rect: rect, fadeIn: 0, fadeOut: 0) == .headTrim)
    let narrow = CGRect(x: 0, y: 0, width: 9, height: 40)
    check("a narrow clip keeps a body between its edges", TimelineHitTesting.clipZone(at: CGPoint(x: 4.5, y: 30), rect: narrow, fadeIn: 0, fadeOut: 0) == .body)

    let scale = TimelineScale(pixelsPerFrame: 2, originFrame: 0)
    let band = TimelineHitTesting.transitionRect(range: 90..<110, scale: scale, top: 0, height: 40)
    check("a transition band straddles its cut", band.minX == 180 && band.maxX == 220)
    check("its edges resize and its middle selects",
          TimelineHitTesting.transitionZone(at: CGPoint(x: 182, y: 20), rect: band) == .leftEdge
          && TimelineHitTesting.transitionZone(at: CGPoint(x: 219, y: 20), rect: band) == .rightEdge
          && TimelineHitTesting.transitionZone(at: CGPoint(x: 200, y: 20), rect: band) == .body)
    let tiny = TimelineHitTesting.transitionRect(range: 99..<101, scale: scale, top: 0, height: 40)
    check("a short transition is still wide enough to grab", tiny.width == TimelineHitTesting.minTransitionWidth && tiny.midX == 200)
}

@MainActor
private func gestureTests() {
    var project = testProject(media: [tenSeconds, soundRef])
    do {
        project = try project.applying(.batch(commands: [
            .insertClip(mediaID: "m10", track: "V1", at: 0, sourceIn: RationalTime(seconds: 1), duration: 60),
            .insertClip(mediaID: "m10", track: "V1", at: 60, sourceIn: RationalTime(seconds: 1), duration: 60),
            .insertClip(mediaID: "sound", track: "A2", at: 200, duration: 30),
        ])).project
    } catch { check("gesture fixture", false, "\(error)"); return }
    let first = project.videoTracks[0].clips[0], second = project.videoTracks[0].clips[1]
    let firstAudio = project.audioTracks[0].clips[0]

    // Move.
    let plan = MovePlan(project: project, anchor: second.id, selection: [])!
    check("a move takes the clip and its linked audio", plan.group == [second.id, project.audioTracks[0].clips[1].id])
    check("a move can't go before frame 0", plan.clampedDelta(-500) == -60)
    check("a move stays on existing tracks", plan.clampedTrackOffset(5, project: project) == 1 && plan.clampedTrackOffset(-1, project: project) == 0)
    check("a move with no change makes no command", plan.command(project: project, delta: 0, trackOffset: 0, mode: .overwrite, duplicate: false) == nil)
    check("a drag right overwrites by default",
          plan.command(project: project, delta: 30, trackOffset: 0, mode: .overwrite, duplicate: false) == .moveClips(ids: [second.id], deltaFrames: 30, toTrack: nil, mode: .overwrite))
    check("⌘⇧-drag inserts",
          plan.command(project: project, delta: -60, trackOffset: 0, mode: .insert, duplicate: false) == .moveClips(ids: [second.id], deltaFrames: -60, toTrack: nil, mode: .insert))
    if let up = plan.command(project: project, delta: 10, trackOffset: 1, mode: .overwrite, duplicate: false) {
        check("a drag up names the destination track", up == .moveClips(ids: [second.id], deltaFrames: 10, toTrack: "V2", mode: .overwrite))
        let moved = try? project.applying(up).project
        check("…and the reducer puts it there, its audio following in time", moved.map { layout($0, "V2") == "[70,130)" && layout($0, "A1") == "[0,60) [70,130)" } ?? false)
    }
    if let copy = plan.command(project: project, delta: 100, trackOffset: 1, mode: .overwrite, duplicate: true) {
        let duplicated = try? project.applying(copy).project
        check("Option-drag copies the clip and its audio to where it's dropped",
              duplicated.map { layout($0, "V1") == "[0,60) [60,120)" && layout($0, "V2") == "[160,220)" && layout($0, "A1") == "[0,60) [60,120) [160,220)" } ?? false)
        check("…linked to each other", duplicated.map { $0.track("V2")!.clips[0].linkID != nil && $0.track("V2")!.clips[0].linkID == $0.track("A1")!.clips[2].linkID } ?? false)
    } else {
        check("Option-drag makes a command", false)
    }

    // Trim.
    let headLimits = TimelineGestures.trimLimits(project: project, clip: second.id, edge: .head, ripple: false)
    check("a head trim stops at the previous clip and the media's start", headLimits == 60...119, "\(String(describing: headLimits))")
    let rippleHead = TimelineGestures.trimLimits(project: project, clip: second.id, edge: .head, ripple: true)
    check("a rippled head trim may reach into the handle past the neighbour", rippleHead?.lowerBound == 30)
    let tailLimits = TimelineGestures.trimLimits(project: project, clip: first.id, edge: .tail, ripple: false)
    check("a tail trim stops at the next clip", tailLimits?.upperBound == 60 && tailLimits?.lowerBound == 1)
    let tailFree = TimelineGestures.trimLimits(project: project, clip: second.id, edge: .tail, ripple: false)
    check("an open tail stops at the media's end", tailFree?.upperBound == 60 + 270)
    check("a trim past its limit is clamped",
          TimelineGestures.trimCommand(project: project, clip: second.id, edge: .tail, toFrame: 10_000, ripple: false) == .trimClip(id: second.id, edge: .tail, toFrame: 330, ripple: false))
    check("a trim that doesn't move makes no command", TimelineGestures.trimCommand(project: project, clip: first.id, edge: .tail, toFrame: 90, ripple: false) == nil)
    check("Option-trim ripples", TimelineGestures.trimCommand(project: project, clip: first.id, edge: .tail, toFrame: 40, ripple: true) == .trimClip(id: first.id, edge: .tail, toFrame: 40, ripple: true))

    // Split.
    check("the blade splits the clip it hits at the frame", TimelineGestures.splitCommand(project: project, clip: first.id, at: 30) == .splitClips(atFrame: 30, ids: [first.id]))
    check("the blade can't split at an edge", TimelineGestures.splitCommand(project: project, clip: first.id, at: 0) == nil && TimelineGestures.splitCommand(project: project, clip: first.id, at: 60) == nil)
    if let withDissolve = try? project.applying(.addTransition(track: "V1", leftClip: first.id, rightClip: second.id, duration: 20)).project {
        check("the blade can't split inside a transition", TimelineGestures.splitCommand(project: withDissolve, clip: first.id, at: 55) == nil)
        let transition = withDissolve.videoTracks[0].transitions[0]
        check("dragging a transition's edge changes its length twice as much",
              TimelineGestures.transitionCommand(project: withDissolve, transition: transition.id, edge: .rightEdge, deltaFrames: 3) == .setTransition(id: transition.id, kind: nil, duration: 26))
        check("…clamped to the cut's handles", TimelineGestures.clampedTransitionDuration(project: withDissolve, transition: transition.id, requested: 1000) == 61)
    }

    // Fades.
    var faded = first
    faded.fadeOut = 20
    check("a fade handle sets the fade", TimelineGestures.fadeCommand(clip: first, fadeIn: true, frames: 15) == .setClip(id: first.id, properties: ClipProperties(fadeIn: 15)))
    check("fades can't overlap", TimelineGestures.fadeCommand(clip: faded, fadeIn: true, frames: 500) == .setClip(id: first.id, properties: ClipProperties(fadeIn: 40)))

    // Drops: overwrite or insert, with linked audio on the matching track.
    check("a drop overwrites at the frame with its audio on A1",
          TimelineGestures.dropCommand(project: project, media: ["m10"], track: "V1", at: 30, insert: false)
          == .insertClip(mediaID: "m10", track: "V1", at: 30, duration: 300, mode: .overwrite, audioTrack: "A1"))
    check("⌘-drop inserts", TimelineGestures.dropCommand(project: project, media: ["m10"], track: "V2", at: 0, insert: true)
          == .insertClip(mediaID: "m10", track: "V2", at: 0, duration: 300, mode: .insert, audioTrack: "A2"))
    check("several items land one after another", TimelineGestures.dropCommand(project: project, media: ["m10", "sound"], track: "A1", at: 0, insert: false)
          == .batch(commands: [.insertClip(mediaID: "m10", track: "A1", at: 0, duration: 300, mode: .overwrite),
                               .insertClip(mediaID: "sound", track: "A1", at: 300, duration: 300, mode: .overwrite)]))
    check("sound can't go on a video track", TimelineGestures.dropCommand(project: project, media: ["sound"], track: "V1", at: 0, insert: false) == nil)

    // Navigation, transitions, links, selection.
    check("↑/↓ step between cuts", TimelineGestures.adjacentCut(project: project, from: 60, forward: true) == 120
          && TimelineGestures.adjacentCut(project: project, from: 60, forward: false) == 0)
    let nearest = TimelineGestures.transitionCuts(project: project, selection: [], playhead: 70, targetVideoTrack: nil)
    check("⌘T with nothing selected picks the cut nearest the playhead", nearest.map(\.frame) == [60] && nearest.first?.track == "V1")
    let selected = TimelineGestures.transitionCuts(project: project, selection: [first.id, firstAudio.id], playhead: 0, targetVideoTrack: nil)
    check("⌘T on a linked selection adds at the video cut only (its audio follows)", selected.count == 1 && selected[0].track == "V1")
    let command = TimelineGestures.addTransitionCommand(project: project, cuts: nearest)
    check("the default is a one-second cross dissolve", command == .addTransition(track: "V1", leftClip: first.id, rightClip: second.id, kind: .crossDissolve, duration: 30))
    check("⌘L unlinks linked clips and links unlinked ones",
          TimelineGestures.linkCommand(project: project, selection: [first.id]) == .unlink(ids: [first.id])
          && TimelineGestures.linkCommand(project: project, selection: [project.audioTracks[1].clips[0].id]) == nil)
    check("disable toggles to disabled while any is enabled",
          TimelineGestures.toggleEnabledCommand(project: project, selection: [first.id]) == .setClip(id: first.id, properties: ClipProperties(enabled: false)))
    let marquee = TimelineGestures.marqueeSelection(project: project, frames: 50..<70, tracks: ["V1"])
    check("a marquee selects the clips it touches on its tracks", marquee == [first.id, second.id])
    let range = TimelineGestures.rangeSelection(project: project, from: first.id, to: project.audioTracks[1].clips[0].id)
    check("⇧-click selects across tracks and time between two clips", range.count == 5)
}

@MainActor
private func inspectorTests() {
    let settings = Settings(width: 1920, height: 1080, fps: .fps30)
    var clip = Clip(id: "c", mediaID: "m", start: 0, duration: 100)
    clip.position = Offset(x: 0.25, y: -0.5)
    clip.crop = Crop(left: 0.1, right: 0.2)
    clip.fadeOut = 30
    check("position reads in pixels", InspectorField.positionX.value(of: clip, settings: settings) == 480
          && InspectorField.positionY.value(of: clip, settings: settings) == -540)
    check("opacity and crop read in percent", InspectorField.opacity.value(of: clip, settings: settings) == 100
          && abs(InspectorField.cropLeft.value(of: clip, settings: settings) - 10) < 1e-9)
    check("setting X keeps Y", InspectorField.positionX.properties(setting: 960, on: clip, settings: settings).position == Offset(x: 0.5, y: -0.5))
    check("setting a crop side keeps the others", InspectorField.cropTop.properties(setting: 5, on: clip, settings: settings).crop == Crop(left: 0.1, top: 0.05, right: 0.2))
    check("crop clamps so the sides never meet", abs((InspectorField.cropLeft.properties(setting: 95, on: clip, settings: settings).crop?.left ?? 0) - 0.799) < 1e-9)
    check("a fade clamps to what the other fade leaves", InspectorField.fadeIn.properties(setting: 90, on: clip, settings: settings).fadeIn == 70)
    check("volume clamps to the reducer's range", InspectorField.volume.properties(setting: 40, on: clip, settings: settings).volume == 24)
    check("an unchanged value makes no command", InspectorField.opacity.command(setting: 100, on: [clip], settings: settings) == nil)
    check("typed values may carry units", InspectorField.opacity.parse("55 %") == 55 && InspectorField.volume.parse("-6dB") == -6 && InspectorField.scale.parse("1,5") == 1.5)
    var other = clip
    other.id = "d"
    other.opacity = 0.5
    check("several clips share a value or show none", InspectorField.positionX.sharedValue(of: [clip, other], settings: settings) == 480
          && InspectorField.opacity.sharedValue(of: [clip, other], settings: settings) == nil)
    check("…and only clips that change get a command",
          InspectorField.opacity.command(setting: 20, on: [clip, other], settings: settings)
          == .batch(commands: [.setClip(id: "c", properties: ClipProperties(opacity: 0.2)), .setClip(id: "d", properties: ClipProperties(opacity: 0.2))]))

    var project = testProject(media: [tenSeconds])
    project = (try? project.applying(.insertClip(mediaID: "m10", track: "V1", at: 0, duration: 60)).project) ?? project
    let video = project.videoTracks[0].clips[0], audio = project.audioTracks[0].clips[0]
    let both = ClipInspection(project: project, ids: [video.id, audio.id])
    check("a video clip shows transform, crop and opacity; with its audio, volume too",
          both.fields.contains(.scale) && both.fields.contains(.cropLeft) && both.fields.contains(.volume) && both.fields.contains(.fadeIn))
    check("volume edits only the audio clips", both.command(.volume, value: -6, settings: project.settings) == .setClip(id: audio.id, properties: ClipProperties(volume: -6)))
    check("scale edits only the video clips", both.command(.scale, value: 2, settings: project.settings) == .setClip(id: video.id, properties: ClipProperties(scale: 2)))
    let audioOnly = ClipInspection(project: project, ids: [audio.id])
    check("an audio clip shows volume and fades only", audioOnly.fields == [.volume, .fadeIn, .fadeOut])
    check("the subject follows the selection",
          InspectorSubject(selection: EditorSelection(), project: project) == .project
          && InspectorSubject(selection: EditorSelection(clips: [video.id, "gone"]), project: project) == .clips([video.id]))
    check("settings commands carry only what changes",
          ProjectSettingsEdit.command(width: 1920, height: 720, project: project) == .setSettings(width: nil, height: 720, fps: nil)
          && ProjectSettingsEdit.command(width: 1920, project: project) == nil)
    check("changing fps with clips asks first", ProjectSettingsEdit.retimesClips(project, to: .fps25) && !ProjectSettingsEdit.retimesClips(Project(), to: .fps25))

    // Undo groups: a scrub is one step.
    let session = EditorSession(project: project, library: MediaLibrary(cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("timeline-tests-\(UUID().uuidString)")))
    let depth = session.undoStack.count
    session.beginUndoGroup("Opacity")
    for value in stride(from: 0.9, through: 0.3, by: -0.1) { try? session.apply(.setClip(id: video.id, properties: ClipProperties(opacity: value))) }
    session.endUndoGroup()
    check("a scrubbed field is one undo step", session.undoStack.count == depth + 1 && session.undoActionName == "Opacity"
          && abs((session.project.clip(video.id)?.opacity ?? 0) - 0.3) < 1e-9)
    session.undo()
    check("undoing it restores the value before the scrub", session.project.clip(video.id)?.opacity == 1)
    session.beginUndoGroup("Insert")
    session.beginUndoGroup("Nested")
    try? session.apply(.addTrack(kind: .video))
    session.endUndoGroup()
    try? session.apply(.addTrack(kind: .audio))
    session.endUndoGroup()
    check("a nested group joins the outer one", session.undoStack.count == depth + 1 && session.undoActionName == "Insert")
    session.close()
}
