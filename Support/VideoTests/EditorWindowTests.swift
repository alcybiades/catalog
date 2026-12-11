import AppKit
import AVFoundation

/// The editor window's pieces: chase seeking, scrub audio, timecode, the
/// playback engine's black tail and project end, documents and recovery,
/// the assistant's context, the media pasteboard, and viewer geometry.
@MainActor
func runEditorWindowTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    print("— Editor window")
    runChaserTests()
    runTimecodeTests()
    runGeometryTests()
    runPasteboardTests()
    await runScrubMixTests(fixtures, library: library)
    await runPlaybackTests(fixtures, library: library)
    await runDocumentTests(fixtures, library: library, directory: directory)
}

// MARK: Chase seeking

@MainActor
private func runChaserTests() {
    var issued: [FrameChaser.Target] = []
    var pending: [() -> Void] = []
    let chaser = FrameChaser { target, done in
        issued.append(target)
        pending.append(done)
    }
    var landed: [Int] = []
    var idle = 0
    chaser.onLanded = { landed.append($0.frame) }
    chaser.onIdle = { idle += 1 }
    func target(_ frame: Int, _ sequence: Int, exact: Bool = true) -> FrameChaser.Target {
        .init(frame: frame, tolerance: exact ? .zero : CMTime(value: 1, timescale: 10), sequence: sequence)
    }
    chaser.chase(target(10, 1))
    chaser.chase(target(20, 2))
    chaser.chase(target(30, 3))
    check("chase: one seek in flight; later targets wait", issued.map(\.frame) == [10] && chaser.pending?.frame == 30 && chaser.coalesced == 1)
    pending.removeFirst()()
    check("chase: when it lands the newest target goes next, skipping the ones in between", issued.map(\.frame) == [10, 30] && landed == [10])
    chaser.chase(target(30, 4))
    check("chase: a target already in flight isn't sent again", issued.count == 2 && chaser.inFlight?.sequence == 4)
    chaser.chase(target(30, 5), force: true)
    check("chase: unless forced (the picture changed under it)", chaser.pending?.frame == 30)
    pending.removeFirst()()
    pending.removeFirst()()
    check("chase: idle once everything has landed", chaser.isIdle && idle == 1 && landed == [10, 30, 30])
    chaser.chase(target(40, 6, exact: false))
    chaser.chase(target(40, 7, exact: true))
    check("chase: an exact target replaces an inexact one in flight", chaser.pending?.exact == true)
    chaser.reset()
    pending.removeFirst()()
    check("chase: reset forgets what waits", chaser.isIdle)

    let fps = FrameRate.fps30
    check("tolerance: exact when slow or stopped", FrameChaser.tolerance(speed: 0, fps: fps) == .zero && FrameChaser.tolerance(speed: 40, fps: fps) == .zero)
    let fast = FrameChaser.tolerance(speed: 300, fps: fps).seconds
    let faster = FrameChaser.tolerance(speed: 2000, fps: fps).seconds
    check("tolerance: small while fast, growing with speed, at most half a second", fast > 0 && fast < 0.6 && faster >= fast && faster <= 0.5 + 1e-9)
    var velocity = ScrubVelocity()
    velocity.add(frame: 0, at: 1.00)
    velocity.add(frame: 6, at: 1.02)
    velocity.add(frame: 12, at: 1.04)
    check("velocity: frames per second from recent positions", abs(velocity.speed(at: 1.04) - 300) < 1)
    check("velocity: zero once the pointer rests", velocity.speed(at: 1.5) == 0)
}

// MARK: Timecode

@MainActor
private func runTimecodeTests() {
    check("timecode: frames as HH:MM:SS:FF", Timecode.string(0, fps: .fps30) == "00:00:00:00" && Timecode.string(30 * 3661 + 7, fps: .fps30) == "01:01:01:07")
    check("timecode: NTSC counts nominal frames", Timecode.string(30, fps: .fps29_97) == "00:00:01:00" && Timecode.string(24, fps: .fps23_976) == "00:00:01:00")
    check("timecode: 25 fps", Timecode.string(25 * 60 + 24, fps: .fps25) == "00:01:00:24")
    check("timecode: parse full", Timecode.frame(from: "01:01:01:07", fps: .fps30) == 30 * 3661 + 7)
    check("timecode: parse short forms from the right", Timecode.frame(from: "2:05", fps: .fps30) == 65 && Timecode.frame(from: "1:00:00", fps: .fps24) == 1440)
    check("timecode: bare digits in pairs", Timecode.frame(from: "1513", fps: .fps30) == 463 && Timecode.frame(from: "5", fps: .fps30) == 5)
    check("timecode: other separators", Timecode.frame(from: "00;00;01;10", fps: .fps30) == 40 && Timecode.frame(from: "1.10", fps: .fps30) == 40)
    check("timecode: relative", Timecode.frame(from: "+10", fps: .fps30, relativeTo: 100) == 110 && Timecode.frame(from: "-1:00", fps: .fps30, relativeTo: 100) == 70)
    check("timecode: overflowing parts carry", Timecode.frame(from: "00:00:00:45", fps: .fps30) == 45)
    check("timecode: junk is refused", Timecode.frame(from: "ab", fps: .fps30) == nil && Timecode.frame(from: "", fps: .fps30) == nil
          && Timecode.frame(from: "1:2:3:4:5", fps: .fps30) == nil)
    for frame in [0, 1, 29, 30, 1799, 108_000] {
        if Timecode.frame(from: Timecode.string(frame, fps: .fps30), fps: .fps30) != frame { check("timecode round trip \(frame)", false) }
    }
    check("timecode: round trips", true)
}

// MARK: Geometry

@MainActor
private func runGeometryTests() {
    var clip = Clip(mediaID: "m", start: 0, duration: 10)
    let render = CGSize(width: 1920, height: 1080)
    var geometry = ClipGeometry(renderSize: render, sourceSize: CGSize(width: 1280, height: 720), clip: clip)
    check("geometry: a fitted source fills the frame", geometry.visibleCorners.first == CGPoint(x: 0, y: 0) && geometry.visibleCorners[2] == CGPoint(x: 1920, y: 1080))
    clip.scale = 0.5
    clip.position = Offset(x: 0.25, y: 0)
    clip.rotation = 90
    geometry = ClipGeometry(renderSize: render, sourceSize: CGSize(width: 1280, height: 720), clip: clip)
    let point = CGPoint(x: 100, y: 200)
    let back = geometry.source(fromFrame: geometry.frame(fromSource: point))
    check("geometry: frame and source points round trip", abs(back.x - point.x) < 1e-6 && abs(back.y - point.y) < 1e-6)
    check("geometry: the anchor follows the position", geometry.anchor == CGPoint(x: 1440, y: 540))
    check("geometry: a move offsets by frame fractions", geometry.moved(by: CGVector(dx: 192, dy: -108)) == Offset(x: 0.35, y: -0.1))
    let corner = geometry.visibleCorners[0]
    let doubled = CGPoint(x: geometry.anchor.x + (corner.x - geometry.anchor.x) * 2, y: geometry.anchor.y + (corner.y - geometry.anchor.y) * 2)
    check("geometry: dragging a corner twice as far doubles the scale", abs(geometry.scaled(from: corner, to: doubled) - 1) < 1e-9)
    let flat = ClipGeometry(renderSize: render, sourceSize: CGSize(width: 1920, height: 1080), clip: Clip(mediaID: "m", start: 0, duration: 1))
    check("geometry: dragging the left edge crops the left", abs(flat.cropped(.left, to: CGPoint(x: 192, y: 500)).left - 0.1) < 1e-9)
    check("geometry: crops stop short of the opposite side", flat.cropped(.right, to: CGPoint(x: -50, y: 0)).right == 0.98)
}

// MARK: Pasteboard

@MainActor
private func runPasteboardTests() {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("catalog-editor-tests-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let a = MediaRef(id: "a", path: "/tmp/a clip.mov", kind: .video, duration: 2)
    let b = MediaRef(id: "b", path: "/tmp/b.wav", kind: .audio, duration: 3)
    EditorPasteboard.write([a, b], to: pasteboard)
    check("pasteboard: pool media round-trips as ids", EditorPasteboard.mediaIDs(from: pasteboard) == ["a", "b"])
    let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    check("pasteboard: with each item's file URL", urls.map(\.path) == ["/tmp/a clip.mov", "/tmp/b.wav"])
    pasteboard.clearContents()
    pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/x.txt") as NSURL])
    check("pasteboard: other files aren't media", EditorPasteboard.mediaIDs(from: pasteboard) == nil && EditorPasteboard.mediaFileURLs(from: pasteboard).isEmpty)
}

// MARK: Scrub audio

@MainActor
private func runScrubMixTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    do {
        let red = try await ref(fixtures["red"]!)
        let pcm = try await library.scrubAudio(red)
        var project = testProject(media: [red])
        edit(&project, .insertClip(mediaID: "red", track: "A1", at: 0, duration: 60))
        let clipID = project.track("A1")!.clips[0].id
        let count = 2304
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count * 2)
        defer { buffer.deallocate() }
        func peak(_ project: Project, at seconds: Double, windowed: Bool = false, rate: Double = 1) -> Float {
            ScrubMix(project: project).render(at: seconds, rate: rate, count: count, audio: ["red": pcm], windowed: windowed, into: buffer)
            return (0..<count * 2).map { abs(buffer[$0]) }.max() ?? 0
        }
        let level = peak(project, at: 1.0)
        check("scrub mix: a clip at unity plays at its level", abs(level - Float(FixtureMedia.toneAmplitude)) < 0.05, "\(level)")
        var quieter = project
        edit(&quieter, .setClip(id: clipID, properties: ClipProperties(volume: -6.0206)))
        check("scrub mix: clip volume", abs(peak(quieter, at: 1.0) - level / 2) < 0.03)
        var faded = project
        edit(&faded, .setClip(id: clipID, properties: ClipProperties(fadeIn: 30)))
        let midFade = peak(faded, at: 0.5 - 0.024)
        check("scrub mix: half way through a fade in, half the level", abs(midFade - level / 2) < 0.06, "\(midFade)")
        var muted = project
        edit(&muted, .setTrack(id: "A1", properties: TrackProperties(muted: true)))
        check("scrub mix: muted tracks are silent", peak(muted, at: 1.0) == 0)
        var disabled = project
        edit(&disabled, .setClip(id: clipID, properties: ClipProperties(enabled: false)))
        check("scrub mix: disabled clips are silent", peak(disabled, at: 1.0) == 0)
        check("scrub mix: nothing past the clip", peak(project, at: 2.5) == 0)
        check("scrub mix: reverse reads backwards at the same level", abs(peak(project, at: 1.0, rate: -1) - level) < 0.05)
        var doubled = project
        edit(&doubled, .insertClip(mediaID: "red", track: "A2", at: 0, duration: 60))
        check("scrub mix: tracks sum", abs(peak(doubled, at: 1.0) - level * 2) < 0.08)
        let windowed = peak(project, at: 1.0, windowed: true)
        check("scrub mix: a grain is windowed (quiet at its ends)", windowed <= level * Float(ScrubMix.overlapGain) + 0.02 && abs(buffer[0]) < 1e-6)

        // Windows a hop apart sum to exactly one.
        let clock = GrainClock(length: count)
        var worst = 0.0
        for index in 0..<clock.hop {
            let sum = (0..<ScrubMix.overlap).map { ScrubMix.hann(index + $0 * clock.hop, count) * ScrubMix.overlapGain }.reduce(0, +)
            worst = max(worst, abs(sum - 1))
        }
        check("scrub mix: overlapping windows add to unity", worst < 1e-9)
        var grains = GrainClock(length: 400)
        check("grain clock: the first grain starts at once", grains.nextStart(head: 1000) == 1000)
        grains.lastStart = 1000
        check("grain clock: the next a hop later", grains.nextStart(head: 1010) == 1100)
        check("grain clock: after a pause, at once again", grains.nextStart(head: 5000) == 5000)
    } catch {
        check("scrub mix", false, "\(error)")
    }
}

// MARK: Playback engine

@MainActor
private func runPlaybackTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    do {
        let red = try await ref(fixtures["red"]!)
        var project = testProject(media: [red])
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, duration: 30, withLinkedAudio: false))
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 30, duration: 15, withLinkedAudio: false))
        let tail = project.track("V1")!.clips[1].id
        edit(&project, .setClip(id: tail, properties: ClipProperties(enabled: false)))
        let session = EditorSession(project: project, library: library)
        await session.waitForMedia()
        let engine = PlaybackEngine(session: session)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentLayoutRect)
        host.wantsLayer = true
        host.layer?.addSublayer(engine.layer)
        window.contentView = host
        engine.attach(to: host)
        check("transport: the engine is the session's", session.transport === engine)
        await waitUntil("composition built") { engine.built?.duration ?? .zero > .zero }
        check("black tail: the composition ends at its last composed clip", engine.compositionEndFrame == 30 && engine.projectEndFrame == 45)
        await waitUntil("first frame") { engine.renderer.currentSourceLane != nil }
        engine.seek(toFrame: 40)
        check("black tail: past the composition the picture is black", engine.renderer.currentSourceLane == nil && session.playhead == 40)
        engine.seek(toFrame: 25)
        engine.play()
        check("play: playing at 1×", engine.isPlaying && engine.rate == 1)
        await waitUntil("reaches the project's end", timeout: 6) { !engine.isPlaying }
        check("black tail: the clock runs through the black to the project's end, then stops", session.playhead == 45 && engine.rate == 0)
        engine.play()
        check("play at the end starts over", session.playhead == 0 && engine.isPlaying)
        engine.pause()
        engine.seek(toFrame: 20)
        engine.shuttle(direction: 1)
        engine.shuttle(direction: 1)
        check("shuttle: L twice is 2×", engine.rate == 2)
        engine.shuttle(direction: -1)
        check("shuttle: J after L reverses at 1×", engine.rate == -1)
        engine.shuttle(direction: -1); engine.shuttle(direction: -1); engine.shuttle(direction: -1); engine.shuttle(direction: -1)
        check("shuttle: tops out at 8×", engine.rate == -8)
        engine.pause()
        check("K pauses", !engine.isPlaying)
        engine.seek(toFrame: 10)
        engine.step(frames: 3)
        check("step: frame-exact", session.playhead == 13)
        engine.beginScrub()
        for frame in stride(from: 13, through: 28, by: 3) { engine.scrub(toFrame: frame) }
        engine.endScrub()
        check("scrub: the playhead follows", session.playhead == 28)

        // An edit while paused shows without a gap; the composition follows.
        try session.apply(.setClip(id: tail, properties: ClipProperties(enabled: true)))
        await waitUntil("rebuilt") { engine.compositionEndFrame == 45 }
        check("an edit rebuilds the composition", engine.compositionEndFrame == 45)
        engine.tearDown()
        check("teardown releases the transport", session.transport == nil)
        window.close()

        let empty = EditorSession(library: library)
        let idle = PlaybackEngine(session: empty)
        idle.play()
        check("an empty project doesn't play", !idle.isPlaying && idle.projectEndFrame == 0)
        idle.tearDown()
        session.close()
        empty.close()
    } catch {
        check("playback", false, "\(error)")
    }
}

// MARK: Documents

@MainActor
private func runDocumentTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    let folder = directory.appendingPathComponent("Documents", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
        // Undo groups: a drag is one step.
        let red = try await ref(fixtures["red"]!)
        var project = testProject(media: [red])
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, withLinkedAudio: false))
        let session = EditorSession(project: project, library: library)
        let clip = session.project.track("V1")!.clips[0].id
        session.beginUndoGroup("Move")
        for step in 1...5 { try session.apply(.setClip(id: clip, properties: ClipProperties(position: Offset(x: Double(step) / 10, y: 0)))) }
        session.endUndoGroup()
        check("undo group: a drag's edits apply live", session.project.clip(clip)?.position.x == 0.5)
        check("undo group: and make one undo step", session.undoStack.count == 1 && session.undoActionName == "Move")
        session.undo()
        check("undo group: undo goes back to before the drag", session.project.clip(clip)?.position == .zero)
        session.beginUndoGroup("Nothing")
        session.endUndoGroup()
        check("undo group: a gesture that changes nothing leaves no step", session.undoStack.isEmpty && session.canRedo)

        // Untitled: recovery copy, Save As, then following the file.
        let windows = VideoEditorWindows.shared
        let controller = windows.show(session, workspace: folder)
        check("documents: an untitled window", controller.displayName == "Untitled Project" && !controller.isUntitledEdited)
        try session.apply(.setClip(id: clip, properties: ClipProperties(opacity: 0.5)))
        check("documents: an edit marks it edited", controller.isUntitledEdited)
        controller.writeRecovery()
        let recovered = VideoRecoveryStore.entry(id: controller.recoveryID)
        check("recovery: an edited untitled project keeps a copy", recovered?.project == session.project)
        check("recovery: listed for the next launch", VideoRecoveryStore.loadAll().contains { $0.id == controller.recoveryID })
        let file = folder.appendingPathComponent("Cut.cve")
        check("documents: Save As writes the file", controller.save(to: file) && session.fileURL == file
              && (try? ProjectFile.read(file).project) == session.project)
        check("recovery: saving removes the copy", VideoRecoveryStore.entry(id: controller.recoveryID) == nil)
        check("documents: opening the same project focuses its window", windows.openProject(file) === controller && windows.controllers.count == 1)

        // Revert to Saved.
        let saved = session.project
        session.autosaveDelay = .seconds(60)
        try session.apply(.setClip(id: clip, properties: ClipProperties(opacity: 0.1)))
        let onDisk = try ProjectFile.read(file).project
        try session.revert(to: onDisk)
        check("documents: revert returns to the file, undoably", session.project == saved && session.undoActionName == "Revert")

        // The assistant's context.
        session.selection.clips = [clip]
        session.playhead = 45
        let context = EditorAssistantContext.context(for: session, title: controller.displayName, workspace: folder)
        let text = context.text ?? ""
        check("context: names the project file and works in its folder", context.kind == .videoProject && text.contains(file.path)
              && context.workingDirectory.standardizedFileURL == folder.standardizedFileURL)
        check("context: format and playhead", text.contains("1920×1080") && text.contains("30 fps") && text.contains("00:00:01:15 (frame 45)"))
        check("context: selection and tracks", text.contains("clip \(clip)") && text.contains("V1: red.mov [0, 90)") && text.contains("A1: empty"))
        check("context: media pool", text.contains("red.mov [id red]: video"))

        // Closing tears the window's engine down and forgets it.
        controller.window?.close()
        check("documents: closing forgets the window and releases playback", windows.controllers.isEmpty && session.transport == nil)

        // Recovered at launch: an untitled copy left behind reopens.
        let orphan = UUID()
        VideoRecoveryStore.write(project, id: orphan, title: "Untitled Project")
        let restoredBefore = windows.controllers.count
        windows.restore()
        let restored = windows.controllers.last
        check("recovery: a copy left by a crash reopens, marked edited", windows.controllers.count == restoredBefore + 1
              && restored?.recoveryID == orphan && restored?.isUntitledEdited == true && restored?.session.project == project)
        restored?.window?.close()
        check("recovery: closing without saving keeps the copy (Quit, not Don't Save)", VideoRecoveryStore.entry(id: orphan) != nil)
        VideoRecoveryStore.remove(id: orphan)
        check("recovery: discarded copies are gone", VideoRecoveryStore.entry(id: orphan) == nil && windows.controllers.isEmpty)
    } catch {
        check("documents", false, "\(error)")
    }
}
