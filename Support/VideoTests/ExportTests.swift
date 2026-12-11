import AVFoundation

/// Runs an export to the end, returning the progress values it reported.
func exportAll(_ built: BuiltComposition, _ preset: ExportPreset, to url: URL) async throws -> [Double] {
    var progress: [Double] = []
    for try await value in Exporter.export(built, preset: preset, to: url) { progress.append(value) }
    return progress
}

/// The codec four-character code of a file's first video track.
func codec(of url: URL) async throws -> String {
    let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first!
    let format = try await track.load(.formatDescriptions).first!
    let code = CMFormatDescriptionGetMediaSubType(format)
    return String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
}

func videoSampleCount(_ url: URL) async throws -> Int {
    let asset = AVURLAsset(url: url)
    let track = try await asset.loadTracks(withMediaType: .video).first!
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var count = 0
    while let buffer = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(buffer) }
    return count
}

func frame(of url: URL, at frame: Int, fps: FrameRate) async -> CGImage? {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    return try? await generator.image(at: fps.time(ofFrame: frame)).image
}

@MainActor
func runExportTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    print("— Export")
    let out = directory.appendingPathComponent("Exports", isDirectory: true)
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    var pool: [MediaRef] = []
    var loaded: [String: LoadedMedia] = [:]
    do {
        for name in ["red", "green"] {
            let media = try await ref(fixtures[name]!)
            pool.append(media)
            loaded[name] = try await library.load(media)
        }
    } catch {
        check("export fixtures load", false, "\(error)")
        return
    }
    var project = testProject(media: pool)
    edit(&project, .setSettings(width: 640, height: 360))
    let first = edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, duration: 30))!.created[0]
    let second = edit(&project, .insertClip(mediaID: "green", track: "V1", at: 30, sourceIn: RationalTime(seconds: 0.5), duration: 30))!.created[0]
    edit(&project, .addTransition(track: "V1", leftClip: first, rightClip: second, duration: 10))
    let built = CompositionBuilder.build(project, media: loaded)
    let fps = FrameRate.fps30

    do {
        let url = out.appendingPathComponent("edit.mp4")
        let progress = try await exportAll(built, ExportPreset(codec: .h264, container: .mp4), to: url)
        check("export reports rising progress ending at 1", progress.last == 1 && zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 }, "\(progress)")
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        check("the export lasts as long as the timeline", abs(duration - 2) < 0.04, "\(duration)")
        check("the export has one frame per timeline frame", try await videoSampleCount(url) == 60)
        check("the export is H.264", try await codec(of: url) == "avc1")
        check("the export has sound", try await !asset.loadTracks(withMediaType: .audio).isEmpty)
        let early = await frame(of: url, at: 10, fps: fps), late = await frame(of: url, at: 50, fps: fps)
        check("exported frames match the timeline", early.flatMap { FixtureMedia.frameNumber(in: $0) } == 10
              && late.flatMap { FixtureMedia.frameNumber(in: $0) } == 15 + 20, "\(String(describing: late.flatMap { FixtureMedia.frameNumber(in: $0) }))")
        let replaced = try await exportAll(built, ExportPreset(codec: .h264, container: .mp4), to: url)
        check("exporting over a file replaces it", replaced.last == 1 && FileManager.default.fileExists(atPath: url.path))

        let hevc = out.appendingPathComponent("edit-720.mov")
        _ = try await exportAll(built, ExportPreset(codec: .hevc, container: .mov, resolution: .p720), to: hevc)
        let size = try await AVURLAsset(url: hevc).loadTracks(withMediaType: .video).first!.load(.naturalSize)
        let hevcCodec = try await codec(of: hevc)
        check("a 720p HEVC export is that size and codec", size == CGSize(width: 1280, height: 720) && hevcCodec == "hvc1", "\(size) \(hevcCodec)")
        let scaled = await frame(of: hevc, at: 10, fps: fps)
        check("a resized export scales the picture, not the edit", scaled.flatMap { FixtureMedia.frameNumber(in: $0) } == 10)

        let prores = out.appendingPathComponent("edit-prores.mov")
        _ = try await exportAll(built, ExportPreset(codec: .proRes422, container: .mov), to: prores)
        check("a ProRes export is ProRes 422", try await codec(of: prores) == "apcn")
    } catch {
        check("export runs", false, "\(error)")
    }

    do {
        _ = try await exportAll(built, ExportPreset(codec: .proRes422, container: .mp4), to: out.appendingPathComponent("bad.mp4"))
        check("ProRes in mp4 is refused", false)
    } catch {
        check("ProRes in mp4 is refused", error as? ExportError == .invalidPreset("ProRes exports go in a .mov file"))
    }

    // Stopping at the first progress report (a minute of 4K ProRes is far from done)
    // leaves neither the file nor a partial one.
    let cancelled = out.appendingPathComponent("cancelled.mov")
    var long = project
    edit(&long, .batch(commands: (2..<40).map { .insertClip(mediaID: "red", track: "V1", at: $0 * 45, duration: 45) }))
    var reported: Double?
    do {
        for try await value in Exporter.export(CompositionBuilder.build(long, media: loaded), preset: ExportPreset(codec: .proRes422, container: .mov, resolution: .p2160), to: cancelled) {
            reported = value
            break
        }
    } catch {
        check("a cancelled export starts", false, "\(error)")
    }
    try? await Task.sleep(for: .milliseconds(500))
    let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).filter { $0.hasPrefix(".") }
    check("a cancelled export leaves no file behind", (reported ?? 1) < 1 && !FileManager.default.fileExists(atPath: cancelled.path) && leftovers.isEmpty,
          "progress \(String(describing: reported)), leftovers \(leftovers)")
    check("every export preset is valid", ExportPreset.all.allSatisfy(\.isValid) && ExportPreset.all.count == 20)
    check("export sizes keep the project's aspect", ExportPreset(resolution: .p1080).renderSize(for: Settings(width: 1440, height: 1080)) == CGSize(width: 1440, height: 1080)
          && ExportPreset(resolution: .p720).renderSize(for: Settings(width: 1080, height: 1920)) == CGSize(width: 406, height: 720))
}
