import AVFoundation

/// Probes a fixture into a pool item with a readable id (its name).
func ref(_ fixture: Fixture) async throws -> MediaRef {
    var media = try await MediaLibrary.probe(fixture.url)
    media.id = fixture.name
    return media
}

/// Renders composition frames exactly as playback would, with zero tolerance.
func render(_ built: BuiltComposition, frame: Int) async -> CGImage? {
    let generator = AVAssetImageGenerator(asset: built.composition)
    generator.videoComposition = built.videoComposition
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    return try? await generator.image(at: built.project.settings.fps.time(ofFrame: frame)).image
}

/// The source frame a fixture shows `offset` project frames after its start,
/// for a clip at `sourceFrame` in its own rate.
func sourceFrame(_ fixture: Fixture, project: FrameRate, offset: Int, from start: Int = 0) -> Int {
    fixture.fps.frame(atSeconds: fixture.fps.seconds(ofFrame: start) + project.seconds(ofFrame: offset))
}

@MainActor
func runMediaTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    print("— Media")
    do {
        let red = try await MediaLibrary.probe(fixtures["red"]!.url)
        check("probe reads a movie", red.kind == .video && abs(red.duration - 3) < 0.01 && red.size == PixelSize(width: 640, height: 360)
              && red.fps == 30 && red.hasVideo && red.hasAudio, "\(red)")
        let portrait = try await MediaLibrary.probe(fixtures["portrait"]!.url)
        check("probe applies the rotation of phone video", portrait.size == PixelSize(width: 360, height: 640), "\(portrait.size)")
        let ntsc = try await MediaLibrary.probe(fixtures["ntsc"]!.url)
        check("probe reads NTSC rates", abs(ntsc.fps - 29.97) < 0.01 && FrameRate.nearestStandard(to: ntsc.fps) == .fps29_97)
        let vfr = try await MediaLibrary.probe(fixtures["vfr"]!.url)
        check("variable frame rate video gets its average rate", abs(vfr.fps - 30) < 1 && abs(vfr.duration - 2) < 0.05,
              "\(vfr.fps) fps, \(vfr.duration) s")
        let tone = try await MediaLibrary.probe(fixtures["tone"]!.url)
        check("probe reads sound files", tone.kind == .audio && !tone.hasVideo && tone.hasAudio && tone.size == .zero && abs(tone.duration - 3) < 0.01)
        let still = try await MediaLibrary.probe(fixtures["still"]!.url)
        check("probe reads stills", still.kind == .image && still.size == PixelSize(width: 800, height: 600) && !still.hasAudio && still.duration == 0)
        let blue = try await MediaLibrary.probe(fixtures["blue"]!.url)
        check("probe reads HEVC in mp4", blue.fps == 25 && blue.size == PixelSize(width: 480, height: 270))
        do {
            _ = try await MediaLibrary.probe(URL(fileURLWithPath: "/nonexistent/clip.mov"))
            check("a missing file is offline", false)
        } catch let error as MediaError {
            check("a missing file is offline", error == .offline(path: "/nonexistent/clip.mov"))
        }
        let text = fixtures["red"]!.url.deletingLastPathComponent().appendingPathComponent("notes.txt")
        try "hello".write(to: text, atomically: true, encoding: .utf8)
        do {
            _ = try await MediaLibrary.probe(text)
            check("a text file isn't media", false)
        } catch {
            check("a text file isn't media", error is MediaError)
        }
        let loadedStill = try await library.load(try await ref(fixtures["still"]!))
        check("a still loads as its generated movie", loadedStill.isStill && loadedStill.videoTrack != nil && loadedStill.naturalSize == CGSize(width: 800, height: 600))
        let loadedPortrait = try await library.load(try await ref(fixtures["portrait"]!))
        check("loading keeps the stored size and the rotation", loadedPortrait.naturalSize == CGSize(width: 640, height: 360) && loadedPortrait.preferredTransform.b == 1)
    } catch {
        check("media probing", false, "\(error)")
    }
}

@MainActor
func runCompositionTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    print("— Composition (frame accuracy)")
    let names = ["red", "green", "blue", "ntsc", "portrait", "still"]
    // Compare against each movie's own decoded colour: encoding and colour
    // management shift saturated colours, and that isn't the composition's doing.
    var fixtures = fixtures
    for name in names where name != "still" {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fixtures[name]!.url))
        generator.appliesPreferredTrackTransform = true
        if let image = try? await generator.image(at: .zero).image { fixtures[name]!.color = FixtureMedia.cornerColor(in: image) }
    }
    var pool: [MediaRef] = []
    var loaded: [String: LoadedMedia] = [:]
    do {
        for name in names {
            let media = try await ref(fixtures[name]!)
            pool.append(media)
            loaded[name] = try await library.load(media)
        }
    } catch {
        check("composition fixtures load", false, "\(error)")
        return
    }
    let offline = MediaRef(id: "gone", path: "/nonexistent/gone.mov", kind: .video, duration: 5, size: PixelSize(width: 640, height: 360), fps: 30, hasAudio: false)
    var project = Project(settings: Settings(width: 640, height: 360, fps: .fps30), media: pool + [offline],
                          videoTracks: [Track(id: "V1", name: "V1"), Track(id: "V2", name: "V2"), Track(id: "V3", name: "V3")],
                          audioTracks: [Track(id: "A1", name: "A1")])
    @discardableResult func put(_ media: String, _ track: String, _ at: Int, _ duration: Int, from sourceFrames: Int = 0, at rate: FrameRate = .fps30) -> String {
        let source = RationalTime(rate.time(ofFrame: sourceFrames))
        return edit(&project, .insertClip(mediaID: media, track: track, at: at, sourceIn: source, duration: duration, withLinkedAudio: false), "composition setup")!.created[0]
    }
    // Cuts, and sources at other rates.
    put("red", "V1", 0, 30)
    put("green", "V1", 30, 30, from: 10)
    put("blue", "V1", 60, 30)
    put("ntsc", "V1", 90, 30)
    // Layers, crops and positions over a full-frame clip.
    put("green", "V1", 120, 90)
    let scaled = put("red", "V2", 120, 30)
    edit(&project, .setClip(id: scaled, properties: ClipProperties(scale: 0.5)))
    let cropped = put("red", "V2", 150, 30)
    edit(&project, .setClip(id: cropped, properties: ClipProperties(crop: Crop(left: 0.5))))
    let moved = put("red", "V2", 180, 30)
    edit(&project, .setClip(id: moved, properties: ClipProperties(position: Offset(x: 0.25), scale: 0.5)))
    // Fades.
    let faded = put("red", "V1", 210, 30)
    edit(&project, .setClip(id: faded, properties: ClipProperties(fadeIn: 10, fadeOut: 10)))
    // A cross dissolve, then a dip to black.
    let outgoing = put("red", "V1", 240, 30)
    let incoming = put("green", "V1", 270, 30, from: 40)
    edit(&project, .addTransition(track: "V1", leftClip: outgoing, rightClip: incoming, duration: 20))
    let dipOut = put("red", "V1", 300, 30)
    let dipIn = put("green", "V1", 330, 30)
    edit(&project, .addTransition(track: "V1", leftClip: dipOut, rightClip: dipIn, kind: .dipToBlack, duration: 20))
    // Rotated video, a still, hidden and disabled clips, offline media.
    put("portrait", "V1", 360, 30)
    put("still", "V1", 390, 40)
    put("green", "V1", 430, 20)
    put("red", "V3", 430, 20)
    edit(&project, .setTrack(id: "V3", properties: TrackProperties(hidden: true)))
    let disabled = put("red", "V1", 450, 20)
    edit(&project, .setClip(id: disabled, properties: ClipProperties(enabled: false)))
    let missing = put("gone", "V1", 470, 20)
    // The composition ends with its last composed clip, so close the timeline with one.
    put("green", "V1", 490, 10)

    let started = Date()
    let built = CompositionBuilder.build(project, media: loaded)
    print("  built \(project.videoTracks.flatMap(\.clips).count) clips in \(Int(Date().timeIntervalSince(started) * 1000)) ms (debug build)")
    check("offline media is skipped and reported", built.offlineClipIDs == [missing] && built.segments[missing] == nil)
    check("disabled clips and hidden tracks are left out", built.segments[disabled] == nil && built.segments.values.allSatisfy { $0.trackID != "V3" })
    check("dissolving clips sit on different composition tracks",
          built.segments[outgoing]!.compositionTrackID != built.segments[incoming]!.compositionTrackID)
    check("clips without a transition share one lane",
          built.segments[dipOut]!.compositionTrackID == built.segments[dipIn]!.compositionTrackID)
    check("a dissolve extends both clips into the overlap",
          built.segments[outgoing]!.timeRange == CMTimeRange(start: FrameRate.fps30.time(ofFrame: 240), duration: FrameRate.fps30.time(ofFrame: 40))
          && built.segments[incoming]!.timeRange.start == FrameRate.fps30.time(ofFrame: 260))
    check("segments map clips to source times", built.segments[incoming]!.sourceStart == FrameRate.fps30.time(ofFrame: 30))
    check("the build is deterministic", CompositionBuilder.build(project, media: loaded).segments == built.segments)

    let red = fixtures["red"]!, green = fixtures["green"]!, blue = fixtures["blue"]!, ntsc = fixtures["ntsc"]!
    let fps = FrameRate.fps30
    var images: [Int: CGImage] = [:]
    let frames = [0, 29, 30, 59, 60, 66, 89, 90, 119, 135, 165, 195, 210, 215, 220, 230, 235, 239,
                  260, 265, 269, 270, 279, 280, 320, 325, 330, 335, 340, 375, 400, 440, 460, 480]
    for frame in frames {
        images[frame] = await render(built, frame: frame)
    }
    func number(_ frame: Int, _ rect: CGRect? = nil) -> Int? { images[frame].flatMap { FixtureMedia.frameNumber(in: $0, rect: rect) } }
    func color(_ frame: Int, x: Int, y: Int) -> RGB { images[frame].map { Pixels($0).color(x: x, y: y) } ?? RGB(r: -1, g: -1, b: -1) }
    func corner(_ frame: Int) -> RGB { images[frame].map { FixtureMedia.cornerColor(in: $0) } ?? RGB(r: -1, g: -1, b: -1) }

    check("every frame renders", images.count == frames.count && images.values.allSatisfy { $0.width == 640 && $0.height == 360 }, "missing \(frames.filter { images[$0] == nil }) sizes \(Set(images.values.map { "\($0.width)x\($0.height)" }))")
    check("the first frame is the first source frame", number(0) == 0 && corner(0).isClose(to: red.color))
    check("the last frame before a cut is the outgoing clip's", number(29) == 29 && corner(29).isClose(to: red.color), "\(String(describing: number(29)))")
    check("the cut frame is the incoming clip's first", number(30) == 10 && corner(30).isClose(to: green.color), "\(String(describing: number(30))) \(corner(30)) vs \(green.color)")
    check("a clip's last frame is exact", number(59) == 39)
    check("25 fps media maps onto 30 fps frames", number(60) == 0 && number(66) == sourceFrame(blue, project: fps, offset: 6)
          && number(89) == sourceFrame(blue, project: fps, offset: 29) && corner(66).isClose(to: blue.color),
          "\(String(describing: number(66))) \(String(describing: number(89)))")
    check("29.97 fps media maps onto 30 fps frames", number(90) == 0 && number(119) == sourceFrame(ntsc, project: fps, offset: 29),
          "\(String(describing: number(119)))")

    // V2 at half size over V1: the middle is red, the edges green, and the red frame is readable in place.
    let middle = CGRect(x: 160, y: 90, width: 320, height: 180)
    check("a scaled layer sits centred over the track below", color(135, x: 320, y: 250).isClose(to: red.color) && color(135, x: 40, y: 320).isClose(to: green.color))
    check("the scaled layer shows the right frame", number(135, middle) == 15, "\(String(describing: number(135, middle)))")
    check("a crop hides that side of the layer", color(165, x: 100, y: 300).isClose(to: green.color) && color(165, x: 540, y: 300).isClose(to: red.color))
    check("a crop doesn't move what it keeps", color(165, x: 330, y: 330).isClose(to: red.color) && color(165, x: 310, y: 330).isClose(to: green.color))
    let right = CGRect(x: 320, y: 90, width: 320, height: 180)
    check("a moved layer is offset by a fraction of the frame", number(195, right) == 15 && color(195, x: 100, y: 180).isClose(to: green.color),
          "\(String(describing: number(195, right)))")

    // Fades ramp to and from black, frame-exactly.
    check("a fade in starts black", corner(210).isClose(to: .black, tolerance: 12), "\(corner(210))")
    check("a fade in is half way at its middle", corner(215).isClose(to: red.color.scaled(0.5), tolerance: 30), "\(corner(215))")
    check("a fade in ends at full level", corner(220).isClose(to: red.color))
    check("a fade out starts at full level", corner(230).isClose(to: red.color))
    check("a fade out is half way at its middle", corner(235).isClose(to: red.color.scaled(0.5), tolerance: 30), "\(corner(235))")
    check("a fade out's last frame is nearly black", corner(239).isClose(to: red.color.scaled(0.1), tolerance: 20), "\(corner(239))")

    // A 20-frame dissolve centred on the cut at 270 runs 260..<280; the outgoing clip fades out over the incoming one.
    check("a dissolve's first frame is all outgoing", number(260) == 20 && corner(260).isClose(to: red.color), "\(corner(260))")
    check("a dissolve ramps linearly", corner(265).isClose(to: RGB.mix(red.color, green.color, 0.25), tolerance: 30), "\(corner(265))")
    check("a dissolve's middle blends both clips evenly", corner(269).isClose(to: RGB.mix(red.color, green.color, 0.45), tolerance: 30)
          && corner(270).isClose(to: RGB.mix(red.color, green.color, 0.5), tolerance: 30), "\(corner(270))")
    check("a dissolve's last frame is nearly all incoming", number(279) == 49, "\(String(describing: number(279)))")
    check("after a dissolve the incoming clip continues exactly", number(280) == 50 && corner(280).isClose(to: green.color))

    // Dip to black: 300..<330 red, 330..<360 green, 20 frames centred on 330.
    check("a dip starts at full level", corner(320).isClose(to: red.color))
    check("a dip fades the outgoing clip out", corner(325).isClose(to: red.color.scaled(0.5), tolerance: 30), "\(corner(325))")
    check("a dip is black at the cut", corner(330).isClose(to: .black, tolerance: 12), "\(corner(330))")
    check("a dip fades the incoming clip in", corner(335).isClose(to: green.color.scaled(0.5), tolerance: 30), "\(corner(335))")
    check("a dip ends at full level", corner(340).isClose(to: green.color) && number(340) == 10)

    // Rotated phone video stands upright, pillarboxed.
    let upright = CGRect(x: 320 - 101.25, y: 0, width: 202.5, height: 360)
    check("rotated video is shown upright", number(375, upright) == 15, "\(String(describing: number(375, upright)))")
    check("portrait video is pillarboxed", color(375, x: 40, y: 180).isClose(to: .black, tolerance: 12)
          && FixtureMedia.cornerColor(in: images[375]!, rect: upright).isClose(to: fixtures["portrait"]!.color))
    let stillRect = CGRect(x: 80, y: 0, width: 480, height: 360)
    check("a still holds for its clip", FixtureMedia.cornerColor(in: images[400]!, rect: stillRect).isClose(to: fixtures["still"]!.color)
          && number(400, stillRect) == 0)
    check("a hidden track doesn't show", corner(440).isClose(to: green.color))
    check("a disabled clip doesn't show", corner(460).isClose(to: .black, tolerance: 12))
    check("offline media leaves black", corner(480).isClose(to: .black, tolerance: 12))

}

/// The mixed audio of a built composition, as mono RMS per 10 ms window.
func mixedLevels(_ built: BuiltComposition) async throws -> [Double] {
    let reader = try AVAssetReader(asset: built.composition)
    let tracks = try await built.composition.loadTracks(withMediaType: .audio)
    let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    output.audioMix = built.audioMix
    reader.add(output)
    reader.startReading()
    var samples: [Float] = []
    while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
        var chunk = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        samples += chunk
    }
    let window = 480
    return stride(from: 0, to: samples.count / 2 - window, by: window).map { start in
        var sum = 0.0
        for frame in start..<(start + window) { sum += Double(samples[frame * 2]) * Double(samples[frame * 2]) }
        return (sum / Double(window)).squareRoot()
    }
}

@MainActor
func runAudioMixTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    print("— Audio mix")
    var pool: [MediaRef] = []
    var loaded: [String: LoadedMedia] = [:]
    do {
        for name in ["tone", "red", "green"] {
            let media = try await ref(fixtures[name]!)
            pool.append(media)
            loaded[name] = try await library.load(media)
        }
    } catch {
        check("audio fixtures load", false, "\(error)")
        return
    }
    var project = testProject(media: pool)
    @discardableResult func put(_ media: String, _ track: String, _ at: Int, _ duration: Int, from seconds: Double = 0) -> String {
        edit(&project, .insertClip(mediaID: media, track: track, at: at, sourceIn: RationalTime(seconds: seconds), duration: duration), "audio setup")!.created[0]
    }
    let faded = put("tone", "A1", 0, 60)
    edit(&project, .setClip(id: faded, properties: ClipProperties(fadeIn: 30)))
    let quiet = put("tone", "A1", 60, 30)
    edit(&project, .setClip(id: quiet, properties: ClipProperties(volume: -6.0206)))
    put("tone", "A2", 90, 30)
    edit(&project, .setTrack(id: "A2", properties: TrackProperties(muted: true)))
    let outgoing = put("red", "A1", 120, 30)
    let incoming = put("green", "A1", 150, 30, from: 0.5)
    edit(&project, .addTransition(track: "A1", leftClip: outgoing, rightClip: incoming, duration: 20))
    let disabled = put("tone", "A1", 200, 30)
    edit(&project, .setClip(id: disabled, properties: ClipProperties(enabled: false)))
    put("tone", "A1", 240, 10) // so the mix runs past the disabled clip

    do {
        let levels = try await mixedLevels(CompositionBuilder.build(project, media: loaded))
        // 10 ms windows: frame f (30 fps) starts at window f * 10 / 3.
        func level(atFrame frame: Double) -> Double {
            let window = Int(frame * 10 / 3)
            return window < levels.count ? levels[window] : 0
        }
        let full = FixtureMedia.toneAmplitude / 2.squareRoot()
        func near(_ value: Double, _ expected: Double, _ tolerance: Double = 0.15) -> Bool { abs(value - expected) <= expected * tolerance + 0.005 }
        check("a fade in starts silent", level(atFrame: 0) < 0.03, "\(level(atFrame: 0))")
        check("a fade in is at half gain half way", near(level(atFrame: 15), full / 2), "\(level(atFrame: 15)) vs \(full / 2)")
        check("after a fade in the level is full", near(level(atFrame: 45), full),
              stride(from: 0, to: 240, by: 5).map { String(format: "%d:%.2f", $0, level(atFrame: Double($0))) }.joined(separator: " "))
        check("clip volume in dB scales the level", near(level(atFrame: 75), full / 2),
              stride(from: 0, to: 240, by: 5).map { String(format: "%d:%.2f", $0, level(atFrame: Double($0))) }.joined(separator: " "))
        check("a muted track is silent", level(atFrame: 105) < 0.005, "\(level(atFrame: 105))")
        check("before a crossfade the outgoing clip is at full level", near(level(atFrame: 135), full), "\(level(atFrame: 135))")
        let both = (2 * pow(full / 2, 2)).squareRoot()
        check("a crossfade's middle mixes both at half gain", near(level(atFrame: 150), both, 0.2), "\(level(atFrame: 150)) vs \(both)")
        check("after a crossfade the incoming clip is at full level", near(level(atFrame: 165), full), "\(level(atFrame: 165))")
        check("a disabled clip is silent", level(atFrame: 215) < 0.005, "\(level(atFrame: 215))")
    } catch {
        check("audio mix reads back", false, "\(error)")
    }
}
