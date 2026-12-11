import Foundation

/// Applies a command, failing the named check if it throws.
@MainActor
@discardableResult
func edit(_ project: inout Project, _ command: EditCommand, _ name: String = #function) -> EditResult? {
    do {
        let result = try project.applying(command)
        project = result.project
        return result
    } catch {
        check("\(name): \(command.op) applies", false, "\(error)")
        return nil
    }
}

/// A project with one ten-second clip with sound at frame 0 of V1 and A1.
@MainActor
func projectWithClip(length: Int = 300, sourceIn: Double = 0) -> (Project, video: String, audio: String) {
    var project = testProject(media: [tenSeconds])
    let result = edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, sourceIn: RationalTime(seconds: sourceIn), duration: length))!
    let video = project.track("V1")!.clips[0].id, audio = project.track("A1")!.clips[0].id
    _ = result
    return (project, video, audio)
}

@MainActor
func runReducerTests() {
    print("— Reducer")
    let fps = FrameRate.fps30

    // MARK: insertClip
    do {
        var project = testProject(media: [tenSeconds])
        let result = edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0))!
        let video = project.track("V1")!.clips, audio = project.track("A1")!.clips
        check("insert defaults to the rest of the media", video.count == 1 && video[0].duration == 300)
        check("insert places linked audio on the matching audio track", audio.count == 1 && audio[0].duration == 300)
        check("video and its audio share a link", video[0].linkID != nil && video[0].linkID == audio[0].linkID)
        check("insert reports both new clips", Set(result.created) == Set([video[0].id, audio[0].id]))

        var project2 = testProject(media: [tenSeconds])
        edit(&project2, .insertClip(mediaID: "m10", track: "V2", at: 10, sourceIn: RationalTime(value: 1001, timescale: 30000), duration: 20, withLinkedAudio: false))
        let clip = project2.track("V2")!.clips[0]
        check("insert keeps an exact rational sourceIn", clip.sourceIn == RationalTime(value: 1001, timescale: 30000) && clip.range == 10..<30)
        check("insert without linked audio leaves audio empty", project2.track("A2")!.clips.isEmpty && project2.track("A1")!.clips.isEmpty)
        expectEditError("insert past the media's end is refused with what remains", containing: "frames remain") {
            _ = try apply(.insertClip(mediaID: "m10", track: "V1", at: 0, sourceIn: RationalTime(seconds: 9), duration: 60), to: project2)
        }
        expectEditError("audio-only media can't go on a video track", containing: "no picture") {
            _ = try apply(.insertClip(mediaID: "sound", track: "V1", at: 0), to: testProject(media: [soundRef]))
        }
        expectEditError("unknown media names the valid ids", containing: "m10 (ten.mov)") {
            _ = try apply(.insertClip(mediaID: "nope", track: "V1", at: 0), to: project2)
        }
        expectEditError("unknown track lists the tracks", containing: "V1 = V1") {
            _ = try apply(.insertClip(mediaID: "m10", track: "V9", at: 0), to: project2)
        }
        var still = testProject(media: [stillRef])
        edit(&still, .insertClip(mediaID: "still", track: "V1", at: 0))
        check("a still defaults to five seconds", still.track("V1")!.clips.first?.duration == 150)
        edit(&still, .insertClip(mediaID: "still", track: "V2", at: 0, duration: 100_000))
        check("a still can last any length", still.track("V2")!.clips.first?.duration == 100_000)
    }

    // MARK: overwrite and insert
    do {
        var (project, video, _) = projectWithClip()
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 100, duration: 30))
        check("overwrite splits the clip it lands inside", layout(project, "V1") == "[0,100) [100,130) [130,300)", layout(project, "V1"))
        check("overwrite splits the linked audio too", layout(project, "A1") == "[0,100) [100,130) [130,300)", layout(project, "A1"))
        let v = project.track("V1")!.clips, a = project.track("A1")!.clips
        check("the left part keeps its id", v[0].id == video)
        check("the right part starts later in the source", v[2].sourceIn == RationalTime(value: 130, timescale: 30))
        check("the right parts are linked to each other", v[2].linkID != nil && v[2].linkID == a[2].linkID && v[2].linkID != v[0].linkID)
        check("the inserted clip is linked to its own audio", v[1].linkID == a[1].linkID && v[1].linkID != v[0].linkID)

        var trimmed = testProject(media: [tenSeconds])
        edit(&trimmed, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100, withLinkedAudio: false))
        edit(&trimmed, .insertClip(mediaID: "m10", track: "V1", at: 100, duration: 100, withLinkedAudio: false))
        edit(&trimmed, .insertClip(mediaID: "m10", track: "V1", at: 80, duration: 40, withLinkedAudio: false))
        check("overwrite across a cut trims both sides", layout(trimmed, "V1") == "[0,80) [80,120) [120,200)", layout(trimmed, "V1"))
        check("the trimmed head advances its source", abs(trimmed.track("V1")!.clips[2].sourceIn.seconds - 20.0 / 30) < 1e-9)
        edit(&trimmed, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 200, withLinkedAudio: false))
        check("overwrite covering clips removes them", layout(trimmed, "V1") == "[0,200)")
    }
    do {
        var project = testProject(media: [tenSeconds])
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 100, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 50, duration: 50, mode: .insert))
        check("insert splits and pushes clips right", layout(project, "V1") == "[0,50) [50,100) [100,150) [150,250)", layout(project, "V1"))
        check("insert keeps the audio in sync", layout(project, "A1") == layout(project, "V1"), layout(project, "A1"))
    }
    do {
        var project = testProject(media: [tenSeconds, silentVideo])
        edit(&project, .insertClip(mediaID: "m10", track: "V2", at: 200, duration: 50, audioTrack: "A2"))
        edit(&project, .insertClip(mediaID: "silent", track: "V2", at: 100, duration: 30, mode: .insert))
        check("insert on a video track shifts its later clip", layout(project, "V2") == "[100,130) [230,280)", layout(project, "V2"))
        check("and the audio linked to it, on another track", layout(project, "A2") == "[230,280)", layout(project, "A2"))
        check("tracks with no link stay put", layout(project, "A1").isEmpty && layout(project, "V1").isEmpty)
    }

    // MARK: locks
    do {
        var (project, video, _) = projectWithClip()
        edit(&project, .setTrack(id: "V1", properties: TrackProperties(locked: true)))
        expectEditError("a locked track refuses inserts", containing: "locked") {
            _ = try apply(.insertClip(mediaID: "m10", track: "V1", at: 400), to: project)
        }
        expectEditError("a locked track refuses trims of linked clips", containing: "locked") {
            _ = try apply(.trimClip(id: project.track("A1")!.clips[0].id, edge: .tail, toFrame: 200), to: project)
        }
        expectEditError("a locked track refuses deletes", containing: "locked") { _ = try apply(.deleteClips(ids: [video]), to: project) }
        expectEditError("a locked track refuses moves", containing: "locked") { _ = try apply(.moveClips(ids: [video], deltaFrames: 10), to: project) }
        edit(&project, .splitClips(atFrame: 150))
        check("a default split skips locked tracks", layout(project, "V1") == "[0,300)" && layout(project, "A1") == "[0,150) [150,300)")
        edit(&project, .setTrack(id: "V1", properties: TrackProperties(locked: false)))
        check("setTrack unlocks", project.track("V1")!.locked == false)
    }

    // MARK: moveClips
    do {
        var project = testProject(media: [tenSeconds])
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 200, duration: 100))
        let first = project.track("V1")!.clips[0].id
        edit(&project, .moveClips(ids: [first], deltaFrames: 150))
        check("move overwrites what it lands on", layout(project, "V1") == "[150,250) [250,300)", layout(project, "V1"))
        check("the linked audio moves with it", layout(project, "A1") == "[150,250) [250,300)", layout(project, "A1"))
        edit(&project, .moveClips(ids: [first], deltaFrames: -150, toTrack: "V2"))
        check("toTrack moves the clip up a track", layout(project, "V2") == "[0,100)" && layout(project, "V1") == "[250,300)")
        check("its linked audio only shifts in time", layout(project, "A1") == "[0,100) [250,300)", layout(project, "A1"))
        expectEditError("moving before frame 0 says the smallest delta", containing: "smallest allowed deltaFrames is 0") {
            _ = try apply(.moveClips(ids: [first], deltaFrames: -10), to: project)
        }
        let lower = project.track("V1")!.clips[0].id
        expectEditError("moving onto a missing track says to add one", containing: "add a track") {
            _ = try apply(.moveClips(ids: [lower, first], deltaFrames: 0, toTrack: "V2"), to: project)
        }
        var inserting = testProject(media: [silentVideo])
        for at in [0, 100, 200] { edit(&inserting, .insertClip(mediaID: "silent", track: "V1", at: at, duration: 100)) }
        let last = inserting.track("V1")!.clips[2].id
        edit(&inserting, .moveClips(ids: [last], deltaFrames: -150, mode: .insert))
        check("an insert move splits at the drop point and pushes the rest", layout(inserting, "V1") == "[0,50) [50,150) [150,200) [200,300)", layout(inserting, "V1"))
    }

    // MARK: trimClip
    do {
        var (project, video, audio) = projectWithClip(length: 300)
        edit(&project, .trimClip(id: video, edge: .tail, toFrame: 400))
        check("a tail trim stops at the end of the media", project.clip(video)!.end == 300)
        edit(&project, .trimClip(id: video, edge: .tail, toFrame: 200))
        check("a trim moves linked clips by the same amount", project.clip(video)!.end == 200 && project.clip(audio)!.end == 200)
        edit(&project, .trimClip(id: video, edge: .head, toFrame: 300))
        check("a head trim leaves at least one frame", project.clip(video)!.duration == 1 && project.clip(video)!.start == 199)
    }
    do {
        var (project, video, _) = projectWithClip(length: 100, sourceIn: 2)
        edit(&project, .moveClips(ids: [video], deltaFrames: 100))
        edit(&project, .trimClip(id: video, edge: .head, toFrame: 0))
        check("a head trim stops at the media's start", project.clip(video)!.start == 40 && project.clip(video)!.sourceIn.seconds == 0)
        edit(&project, .trimClip(id: video, edge: .head, toFrame: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 60, withLinkedAudio: false))
        edit(&project, .trimClip(id: video, edge: .head, toFrame: 0))
        check("a head trim stops at the previous clip", project.clip(video)!.start == 60, "\(project.clip(video)!.start)")
        let next = edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 250, duration: 20, withLinkedAudio: false))!.created[0]
        edit(&project, .trimClip(id: video, edge: .tail, toFrame: 400))
        check("a tail trim stops at the next clip", project.clip(video)!.end == 250 && project.clip(next)!.start == 250)
    }
    do {
        var project = testProject(media: [tenSeconds])
        for at in [0, 100, 200] { edit(&project, .insertClip(mediaID: "m10", track: "V1", at: at, duration: 100)) }
        let clips = project.track("V1")!.clips
        edit(&project, .trimClip(id: clips[0].id, edge: .tail, toFrame: 70, ripple: true))
        check("a ripple trim pulls later clips left", layout(project, "V1") == "[0,70) [70,170) [170,270)", layout(project, "V1"))
        check("on the linked audio track too", layout(project, "A1") == layout(project, "V1"), layout(project, "A1"))
        let source = project.clip(clips[1].id)!.sourceIn
        edit(&project, .trimClip(id: clips[1].id, edge: .head, toFrame: 90, ripple: true))
        check("a ripple head trim keeps the clip's start", project.clip(clips[1].id)!.range == 70..<150, "\(project.clip(clips[1].id)!.range)")
        check("and takes the frames from its source", project.clip(clips[1].id)!.sourceIn == source.adding(frames: 20, at: fps))
        check("and pulls what follows", project.clip(clips[2].id)!.start == 150)
        edit(&project, .trimClip(id: clips[2].id, edge: .tail, toFrame: 500, ripple: true))
        check("a ripple tail extension is still clamped to the media", project.clip(clips[2].id)!.end == 450, "\(project.clip(clips[2].id)!.range)")
    }
    do {
        var project = testProject(media: [silentVideo, tenSeconds])
        edit(&project, .insertClip(mediaID: "silent", track: "V1", at: 0, duration: 100))
        edit(&project, .insertClip(mediaID: "silent", track: "V1", at: 100, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V2", at: 150, duration: 40, withLinkedAudio: false))
        edit(&project, .link(ids: [project.track("V1")!.clips[1].id, project.track("V2")!.clips[0].id]))
        edit(&project, .insertClip(mediaID: "silent", track: "V2", at: 50, duration: 80))
        let first = project.track("V1")!.clips[0].id
        edit(&project, .trimClip(id: first, edge: .tail, toFrame: 40, ripple: true))
        check("a ripple stops where a linked track has no room", layout(project, "V1") == "[0,80) [80,180)", layout(project, "V1") + " / " + layout(project, "V2"))
        check("keeping the linked clip in sync", layout(project, "V2") == "[50,130) [130,170)", layout(project, "V2"))
    }

    // MARK: splitClips
    do {
        var (project, video, audio) = projectWithClip()
        edit(&project, .setClip(id: video, properties: ClipProperties(fadeIn: 10, fadeOut: 20)))
        let result = edit(&project, .splitClips(atFrame: 100))!
        let v = project.track("V1")!.clips, a = project.track("A1")!.clips
        check("split cuts every clip under the frame", layout(project, "V1") == "[0,100) [100,300)" && layout(project, "A1") == "[0,100) [100,300)")
        check("the left part keeps the fade in, the right the fade out", v[0].fadeIn == 10 && v[0].fadeOut == 0 && v[1].fadeIn == 0 && v[1].fadeOut == 20)
        check("the right parts are linked", v[1].linkID != nil && v[1].linkID == a[1].linkID && v[1].linkID != v[0].linkID)
        check("split reports the new right parts and changed left parts", result.created.count == 2 && Set(result.changed) == [video, audio])
        expectEditError("split outside a named clip says its range", containing: "frames 0..<100") {
            _ = try apply(.splitClips(atFrame: 150, ids: [video]), to: project)
        }
        expectEditError("split where nothing is", containing: "nothing to split") { _ = try apply(.splitClips(atFrame: 1000), to: project) }
        edit(&project, .splitClips(atFrame: 50, ids: [audio]))
        check("a named split also splits linked clips", layout(project, "V1") == "[0,50) [50,100) [100,300)")
    }
    do {
        var project = testProject(media: [tenSeconds])
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100, withLinkedAudio: false))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 100, sourceIn: RationalTime(seconds: 5), duration: 100, withLinkedAudio: false))
        let clips = project.track("V1")!.clips
        let transition = edit(&project, .addTransition(track: "V1", leftClip: clips[0].id, rightClip: clips[1].id, duration: 20))!.created[0]
        expectEditError("split inside a transition is refused", containing: "inside transition") { _ = try apply(.splitClips(atFrame: 95), to: project) }
        edit(&project, .splitClips(atFrame: 50))
        let after = project.track("V1")!.transitions.first { $0.id == transition }
        check("splitting the outgoing clip re-points the transition to its right part",
              after?.leftClip == project.track("V1")!.clips[1].id && after?.rightClip == clips[1].id)
    }

    // MARK: deleteClips
    do {
        var project = testProject(media: [tenSeconds])
        for at in [0, 100, 200] { edit(&project, .insertClip(mediaID: "m10", track: "V1", at: at, duration: 100)) }
        let clips = project.track("V1")!.clips
        var lifted = project
        let result = edit(&lifted, .deleteClips(ids: [clips[1].id]))!
        check("delete removes the clip and its linked audio, leaving a gap", layout(lifted, "V1") == "[0,100) [200,300)" && layout(lifted, "A1") == "[0,100) [200,300)")
        check("delete reports both removed", result.removed.count == 2)
        edit(&project, .deleteClips(ids: [clips[1].id], ripple: true))
        check("ripple delete closes the gap on both tracks", layout(project, "V1") == "[0,100) [100,200)" && layout(project, "A1") == "[0,100) [100,200)")
        var blocked = testProject(media: [tenSeconds, silentVideo])
        for at in [0, 100, 200] { edit(&blocked, .insertClip(mediaID: "m10", track: "V1", at: at, duration: 100)) }
        edit(&blocked, .insertClip(mediaID: "silent", track: "V2", at: 200, duration: 60))
        edit(&blocked, .link(ids: [blocked.track("V1")!.clips[2].id, blocked.track("V2")!.clips[0].id]))
        edit(&blocked, .insertClip(mediaID: "silent", track: "V2", at: 120, duration: 50))
        edit(&blocked, .deleteClips(ids: [blocked.track("V1")!.clips[1].id], ripple: true))
        check("ripple delete closes only as far as linked tracks allow", layout(blocked, "V1") == "[0,100) [170,270)" && layout(blocked, "A1") == "[0,100) [170,270)",
              layout(blocked, "V1") + " / " + layout(blocked, "A1"))
        check("moving linked clips on other tracks with it", layout(blocked, "V2") == "[120,170) [170,230)", layout(blocked, "V2"))
    }

    // MARK: duplicate and paste
    do {
        var (project, video, _) = projectWithClip(length: 100)
        let result = edit(&project, .duplicateClips(ids: [video]))!
        check("duplicate goes right after the originals", layout(project, "V1") == "[0,100) [100,200)" && layout(project, "A1") == "[0,100) [100,200)")
        let copies = result.created.compactMap { project.clip($0) }
        check("duplicates are linked to each other, not to the originals",
              copies.count == 2 && copies[0].linkID == copies[1].linkID && copies[0].linkID != project.clip(video)!.linkID)
        edit(&project, .duplicateClips(ids: [video], at: 50))
        check("duplicate at a frame overwrites", layout(project, "V1") == "[0,50) [50,150) [150,200)", layout(project, "V1"))

        let copied = [
            CopiedClip(clip: Clip(id: "x", mediaID: "m10", start: 0, duration: 30, linkID: "L"), kind: .video, trackOffset: 2),
            CopiedClip(clip: Clip(id: "y", mediaID: "m10", start: 0, duration: 30, linkID: "L"), kind: .audio, trackOffset: 0),
        ]
        var pasted = testProject(media: [tenSeconds])
        let paste = edit(&pasted, .pasteClips(clips: copied, at: 60, videoTrack: "V2", audioTrack: "A2"))!
        check("paste adds the tracks it needs", pasted.videoTracks.count == 4 && layout(pasted, pasted.videoTracks[3].id) == "[60,90)")
        check("paste lands on the targeted audio track", layout(pasted, "A2") == "[60,90)")
        let pastedClips = paste.created.compactMap { pasted.clip($0) }
        check("pasted clips get new ids and a new shared link", pastedClips.count == 2 && !paste.created.contains("x")
              && pastedClips[0].linkID == pastedClips[1].linkID && pastedClips[0].linkID != "L")
        expectEditError("paste of media not in the pool is refused", containing: "no media with id") {
            _ = try apply(.pasteClips(clips: copied, at: 0), to: testProject())
        }
    }

    // MARK: setClip, link
    do {
        var (project, video, audio) = projectWithClip(length: 100)
        edit(&project, .setClip(id: video, properties: ClipProperties(opacity: 0.5, crop: Crop(left: 0.1), position: Offset(x: 0.25), scale: 2, rotation: 90)))
        let clip = project.clip(video)!
        check("setClip sets what it names and keeps the rest", clip.opacity == 0.5 && clip.crop.left == 0.1 && clip.scale == 2 && clip.rotation == 90 && clip.volume == 0)
        expectEditError("fades longer than the clip are refused with its length", containing: "100 frames") {
            _ = try apply(.setClip(id: video, properties: ClipProperties(fadeIn: 60, fadeOut: 60)), to: project)
        }
        expectEditError("opacity outside 0...1 is refused", containing: "0...1") {
            _ = try apply(.setClip(id: video, properties: ClipProperties(opacity: 1.5)), to: project)
        }
        expectEditError("a crop removing everything is refused", containing: "below 1") {
            _ = try apply(.setClip(id: video, properties: ClipProperties(crop: Crop(left: 0.6, right: 0.5))), to: project)
        }
        edit(&project, .unlink(ids: [video]))
        check("unlink clears both ends of a pair", project.clip(video)!.linkID == nil && project.clip(audio)!.linkID == nil)
        edit(&project, .moveClips(ids: [video], deltaFrames: 100))
        check("unlinked clips move alone", project.clip(audio)!.start == 0)
        edit(&project, .link(ids: [video, audio]))
        check("link joins clips again", project.clip(video)!.linkID != nil && project.clip(video)!.linkID == project.clip(audio)!.linkID)
    }

    // MARK: transitions
    do {
        var project = testProject(media: [tenSeconds])
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 100, sourceIn: RationalTime(seconds: 1), duration: 100))
        let v = project.track("V1")!.clips, a = project.track("A1")!.clips
        let handles = project.cutHandles(left: v[0].id, right: v[1].id)!
        check("cut handles count unused source on each side", handles.leftTail == 200 && handles.rightHead == 30)
        check("the longest centred dissolve fits the smaller handle", handles.maxCrossDissolve == 61, "\(handles)")
        let result = edit(&project, .addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, duration: 100))!
        let transition = project.track("V1")!.transitions.first!
        check("a dissolve's duration clamps to its handles", transition.duration == 61)
        check("a video dissolve crossfades the linked audio", project.track("A1")!.transitions.first?.leftClip == a[0].id && result.created.count == 2)
        expectEditError("a second transition on a cut is refused", containing: "setTransition") {
            _ = try apply(.addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, duration: 10), to: project)
        }
        edit(&project, .trimClip(id: v[1].id, edge: .head, toFrame: 80, ripple: true))
        check("an edit that takes handles away shortens the transition", project.track("V1")!.transitions.first?.duration == 21,
              "\(project.track("V1")!.transitions)")
        edit(&project, .trimClip(id: v[1].id, edge: .head, toFrame: 70, ripple: true))
        check("an edit that takes all handles away removes it", project.track("V1")!.transitions.isEmpty)
        expectEditError("a dissolve without handles explains what's missing", containing: "0 before its start") {
            _ = try apply(.addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, duration: 10), to: project)
        }
        edit(&project, .addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, kind: .dipToBlack, duration: 30))
        let dip = project.track("V1")!.transitions.first!
        check("a dip to black needs no handles", dip.kind == .dipToBlack && dip.duration == 30)
        edit(&project, .setTransition(id: dip.id, duration: 500))
        check("setTransition clamps to the clips' lengths", project.transition(dip.id)?.transition.duration == 201)
        expectEditError("switching to a dissolve without handles is refused", containing: "no handles") {
            _ = try apply(.setTransition(id: dip.id, kind: .crossDissolve), to: project)
        }
        edit(&project, .trimClip(id: v[0].id, edge: .tail, toFrame: 90))
        check("a cut that stops being a cut loses its transition", project.track("V1")!.transitions.isEmpty)
        expectEditError("transitions need adjacent clips", containing: "aren't adjacent") {
            _ = try apply(.addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, kind: .dipToBlack, duration: 10), to: project)
        }
        var removable = project
        edit(&removable, .trimClip(id: v[0].id, edge: .tail, toFrame: 100))
        let id = edit(&removable, .addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, kind: .dipToBlack, duration: 10))!.created[0]
        edit(&removable, .removeTransition(id: id))
        check("removeTransition removes it", removable.track("V1")!.transitions.isEmpty)
    }

    // MARK: tracks, media, settings
    do {
        var project = testProject(media: [tenSeconds])
        let added = edit(&project, .addTrack(kind: .video))!.created[0]
        check("addTrack names the track after its position", project.track(added)?.name == "V3" && project.videoTracks.last?.id == added)
        let below = edit(&project, .addTrack(kind: .audio, at: 0))!.created[0]
        check("addTrack inserts at an index", project.audioTracks.first?.id == below && project.track(below)?.name == "A3")
        expectEditError("audio tracks don't hide", containing: "mute") { _ = try apply(.setTrack(id: "A1", properties: TrackProperties(hidden: true)), to: project) }
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 30, audioTrack: "A1"))
        edit(&project, .removeTrack(id: "V1"))
        check("removeTrack drops its clips and unlinks their partners", project.track("V1") == nil && project.track("A1")!.clips.first?.linkID == nil)
        edit(&project, .importMedia(media: [MediaRef(path: tenSeconds.path, kind: .video, duration: 10)]))
        check("importMedia skips a file already in the pool", project.media.count == 1)
        edit(&project, .removeMedia(ids: ["m10"]))
        check("removeMedia removes the clips using it", project.media.isEmpty && project.track("A1")!.clips.isEmpty)

        var timed = testProject(media: [tenSeconds])
        edit(&timed, .insertClip(mediaID: "m10", track: "V1", at: 30, duration: 31))
        edit(&timed, .setSettings(fps: .fps60))
        check("changing the frame rate keeps clips at the same seconds", layout(timed, "V1") == "[60,122)", layout(timed, "V1"))
        expectEditError("unsupported frame rates list the valid ones", containing: "30000/1001") { _ = try apply(.setSettings(fps: FrameRate(17)), to: timed) }
        expectEditError("odd sizes are refused", containing: "even") { _ = try apply(.setSettings(width: 1081), to: timed) }
    }

    // MARK: batch
    do {
        let project = testProject(media: [tenSeconds])
        expectEditError("a failing batch names the failing command", containing: "batch command 1 (trimClip)") {
            _ = try apply(.batch(commands: [.insertClip(mediaID: "m10", track: "V1", at: 0), .trimClip(id: "missing", edge: .head, toFrame: 0)]), to: project)
        }
        var batched = project
        let result = edit(&batched, .batch(commands: [
            .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100),
            .splitClips(atFrame: 50),
            .setSettings(width: 1280, height: 720),
        ]))!
        check("a batch applies every command", layout(batched, "V1") == "[0,50) [50,100)" && batched.settings.width == 1280)
        check("a batch reports everything it created", result.created.count == 4 && result.diff.settingsChanged)
    }

    // MARK: queries
    do {
        var project = testProject(media: [tenSeconds])
        edit(&project, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100))
        edit(&project, .insertClip(mediaID: "m10", track: "V2", at: 50, duration: 100, withLinkedAudio: false))
        check("clips(at:) lists every clip under a frame", project.clips(at: 60).map { project[clip: $0].mediaID }.count == 3)
        check("duration is the last clip's end", project.duration == 150)
        check("cutPoints lists every edge once", project.cutPoints() == [0, 50, 100, 150])
        check("freeRanges lists the gaps", project.track("V2")!.freeRanges(in: 0..<300) == [0..<50, 150..<300])
        let video = project.track("V1")!.clips[0]
        check("linkedClips includes the clip and its audio", Set(project.linkedClips(of: video.id)) == [video.id, project.track("A1")!.clips[0].id])
        check("handles count both sides", project.handles(of: video) == Handles(head: 0, tail: 200))
    }
}

@MainActor
func runCommandJSONTests() {
    print("— Command JSON")
    let commands: [EditCommand] = [
        .importMedia(media: [tenSeconds]), .removeMedia(ids: ["a"]), .relinkMedia(media: stillRef),
        .addTrack(kind: .audio, at: 1), .removeTrack(id: "t"), .setTrack(id: "t", properties: TrackProperties(name: "Dialog", muted: true)),
        .insertClip(mediaID: "m", track: "V1", at: 5, sourceIn: RationalTime(value: 1001, timescale: 30000), duration: 9, mode: .insert, withLinkedAudio: false, audioTrack: "A2"),
        .moveClips(ids: ["a", "b"], deltaFrames: -3, toTrack: "V2", mode: .insert), .trimClip(id: "a", edge: .tail, toFrame: 9, ripple: true),
        .splitClips(atFrame: 4, ids: ["a"]), .splitClips(atFrame: 4), .deleteClips(ids: ["a"], ripple: true), .duplicateClips(ids: ["a"], at: 3),
        .pasteClips(clips: [CopiedClip(clip: Clip(id: "c", mediaID: "m", start: 0, duration: 3), kind: .video, trackOffset: 1)], at: 7, videoTrack: "V1", audioTrack: nil),
        .setClip(id: "a", properties: ClipProperties(enabled: false, volume: -6, crop: Crop(top: 0.2), position: Offset(y: 0.1))),
        .link(ids: ["a", "b"]), .unlink(ids: ["a"]),
        .addTransition(track: "V1", leftClip: "a", rightClip: "b", kind: .dipToBlack, duration: 12, withLinkedAudio: false),
        .setTransition(id: "x", kind: .crossDissolve, duration: 3), .removeTransition(id: "x"),
        .setSettings(width: 1280, height: 720, fps: .fps29_97),
        .batch(commands: [.splitClips(atFrame: 1), .removeTransition(id: "y")]),
    ]
    var roundTrips = true
    for command in commands {
        let data = try! JSONEncoder().encode(command)
        if (try? JSONDecoder().decode(EditCommand.self, from: data)) != command { roundTrips = false; print("  mismatch: \(String(decoding: data, as: UTF8.self))") }
    }
    check("every command round-trips through JSON", roundTrips)
    let written = #"{"op": "insertClip", "mediaID": "m", "track": "V1", "at": 0}"#
    check("hand-written commands get their defaults",
          (try? JSONDecoder().decode(EditCommand.self, from: Data(written.utf8))) == .insertClip(mediaID: "m", track: "V1", at: 0, mode: .overwrite, withLinkedAudio: true))
    let secondsJSON = #"{"op": "insertClip", "mediaID": "m", "track": "V1", "at": 0, "sourceIn": 1.5}"#
    if case .insertClip(_, _, _, let sourceIn, _, _, _, _)? = try? JSONDecoder().decode(EditCommand.self, from: Data(secondsJSON.utf8)) {
        check("sourceIn may be written as seconds", sourceIn?.seconds == 1.5)
    } else { check("sourceIn may be written as seconds", false) }
    do {
        _ = try JSONDecoder().decode(EditCommand.self, from: Data(#"{"op": "explode"}"#.utf8))
        check("an unknown op is refused", false)
    } catch {
        check("an unknown op lists the valid ones", "\(error)".contains("insertClip, moveClips"))
    }
    let fpsJSON = try! JSONDecoder().decode([FrameRate].self, from: Data(#"[30, "30000/1001", 29.97, 23.976]"#.utf8))
    check("frame rates read as numbers, fractions and decimals", fpsJSON == [.fps30, .fps29_97, .fps29_97, .fps23_976])
    check("fractional frame rates write as fractions", String(decoding: try! JSONEncoder().encode([FrameRate.fps59_94, .fps25]), as: UTF8.self) == #"["60000\/1001",25]"#)
}
