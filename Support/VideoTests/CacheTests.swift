import AVFoundation

/// Every file under a folder, relative, with its modification date.
func listing(_ folder: URL) -> [String: Date] {
    var result: [String: Date] = [:]
    guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return result }
    for case let url as URL in enumerator {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        result[String(url.resolvingSymlinksInPath().path.dropFirst(folder.resolvingSymlinksInPath().path.count + 1))] = date
    }
    return result
}

@MainActor
func runCacheTests(_ fixtures: [String: Fixture], directory: URL) async {
    print("— Caches")
    let cache = directory.appendingPathComponent("Caches-\(UUID().uuidString)", isDirectory: true)
    let library = MediaLibrary(cacheDirectory: cache)
    check("test runs keep caches in their own folder", MediaLibrary.defaultCacheDirectory.path.hasPrefix(AppState.supportDirectory.path))
    do {
        let red = try await ref(fixtures["red"]!), portrait = try await ref(fixtures["portrait"]!)
        let still = try await ref(fixtures["still"]!), tone = try await ref(fixtures["tone"]!)
        let key = try ContentKey.of(red.url)

        let thumbnail = try await library.thumbnail(red, at: 1.0, height: 80)
        check("a thumbnail comes at the next stored height", thumbnail.height == 96 && abs(thumbnail.width - 171) <= 1, "\(thumbnail.width)×\(thumbnail.height)")
        check("a thumbnail shows the frame", FixtureMedia.cornerColor(in: thumbnail).isClose(to: fixtures["red"]!.color, tolerance: 30))
        check("thumbnails are kept as files under the content key", FileManager.default.fileExists(atPath: cache.appendingPathComponent("\(key)/thumbs-96/2.jpg").path))
        let tall = try await library.thumbnail(portrait, at: 0, height: 192)
        check("a rotated video's thumbnail stands upright", tall.height == 192 && tall.width == 108, "\(tall.width)×\(tall.height)")
        let stillThumbnail = try await library.thumbnail(still, at: 50, height: 96)
        check("a still has a thumbnail at any time", stillThumbnail.height == 96 && stillThumbnail.width == 128)
        do {
            _ = try await library.thumbnail(tone, at: 0, height: 96)
            check("sound has no thumbnail", false)
        } catch {
            check("sound has no thumbnail", error as? MediaError == .noVideo(path: tone.path))
        }

        let audio = try await library.scrubAudio(tone)
        check("scrub audio decodes the whole file", abs(audio.frameCount - 144_000) < 2_000 && audio.sampleRate == 48_000, "\(audio.frameCount)")
        let loudest = audio.withSamples { samples in samples[96_000..<97_000].map { abs(Int($0)) }.max() ?? 0 }
        check("scrub audio keeps the level", abs(Double(loudest) / 32768 - FixtureMedia.toneAmplitude) < 0.02, "\(loudest)")
        let peaks = try await library.peaks(tone, range: 0..<3, buckets: 30)
        check("peaks span the range in buckets", peaks.count == 30)
        check("peaks follow the waveform", peaks.allSatisfy { abs($0.max - 0.5) < 0.02 && abs($0.min + 0.5) < 0.02 }, "\(peaks.prefix(2))")
        let fine = try await library.peaks(tone, range: 1..<1.001, buckets: 48)
        check("peaks finer than the pyramid read the samples", fine.count == 48 && fine.allSatisfy { $0.max <= 0.51 && $0.min >= -0.51 }
              && fine.contains { $0.max > 0.2 })
        let movieAudio = try await library.peaks(red, range: 0..<3, buckets: 10)
        check("peaks come from a movie's sound too", movieAudio.dropFirst().allSatisfy { abs($0.max - 0.5) < 0.08 }, "\(movieAudio)")

        // Background preparation reports progress and leaves every cache in place.
        let green = try await ref(fixtures["green"]!)
        var progress: [Double] = []
        for try await value in library.prepare(green) { progress.append(value) }
        let greenKey = try ContentKey.of(green.url)
        let files = listing(cache.appendingPathComponent(greenKey))
        check("prepare reports rising progress to 1", progress.last == 1 && zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 } && progress.count > 3)
        check("prepare makes thumbnails, peaks and scrub audio", files.keys.filter { $0.hasPrefix("thumbs-96/") }.count == 6
              && files["audio-48000.pcm"] != nil && files["peaks-48000.bin"] != nil, "\(files.keys.sorted())")

        // A new library (a later launch) reuses the files instead of making them again.
        let before = listing(cache)
        let relaunched = MediaLibrary(cacheDirectory: cache)
        _ = try await relaunched.thumbnail(green, at: 0.5, height: 96)
        _ = try await relaunched.peaks(green, range: 0..<1, buckets: 4)
        _ = try await relaunched.load(still)
        _ = try await relaunched.load(still)
        let after = listing(cache)
        check("caches are reused across launches", before.allSatisfy { after[$0.key] == $0.value })
        check("a still's movie is made once", after.keys.filter { $0.hasSuffix("still.mov") }.count == 1)

        // Cancelling preparation leaves no half-written files.
        let blue = try await ref(fixtures["blue"]!)
        let task = Task { for try await _ in library.prepare(blue) {} }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        _ = try? await task.value
        try? await Task.sleep(for: .milliseconds(300))
        check("cancelled preparation leaves no partial files", !listing(cache).keys.contains { $0.contains(".partial") || $0.contains("still.") && !$0.hasSuffix("still.mov") })

        // Editing a file gives it a new key, so stale caches are never used.
        let copy = directory.appendingPathComponent("copy.wav")
        try FileManager.default.copyItem(at: tone.url, to: copy)
        let original = try ContentKey.of(copy)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: copy.path)
        check("a modified file gets a new cache key", try ContentKey.of(copy) != original)
        let renamed = directory.appendingPathComponent("renamed.wav")
        let modifiedKey = try ContentKey.of(copy)
        try FileManager.default.moveItem(at: copy, to: renamed)
        check("a renamed file keeps its cache key", try ContentKey.of(renamed) == modifiedKey)
    } catch {
        check("caches", false, "\(error)")
    }
}
