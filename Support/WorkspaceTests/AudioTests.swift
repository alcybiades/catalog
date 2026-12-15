import AppKit
import AVFoundation

// The audio viewer: the waveform reducer's arithmetic, the loader (cached,
// progressive, a two-hour file without stalling the main thread), the pane
// (loads, reports duration and tags, seeks, draws a waveform that isn't
// flat, stops when its tab goes away) and the assistant's view of it.
// Fixtures are generated: sine tones written with AVAudioFile.

/// Runs the main run loop until `condition` or `seconds` pass.
private func runLoop(_ seconds: Double, until condition: () -> Bool = { false }) {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
}

/// A sine tone, `channels` wide, whose loudness follows `envelope(t)` (0–1).
@discardableResult
private func writeTone(_ url: URL, seconds: Double, sampleRate: Double = 44100, channels: Int = 1, hertz: Double = 440,
                       format: AudioFormatID = kAudioFormatLinearPCM, envelope: (Double) -> Double) -> Bool {
    try? FileManager.default.removeItem(at: url)
    var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels]
    if format == kAudioFormatLinearPCM {
        settings[AVLinearPCMBitDepthKey] = 16
        settings[AVLinearPCMIsFloatKey] = false
        settings[AVLinearPCMIsBigEndianKey] = false
    } else {
        settings[AVEncoderBitRateKey] = 128_000
    }
    guard let file = try? AVAudioFile(forWriting: url, settings: settings) else { return false }
    let chunk = AVAudioFrameCount(sampleRate * 10)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { return false }
    let total = Int(seconds * sampleRate)
    var written = 0
    while written < total {
        let count = min(Int(chunk), total - written)
        for channel in 0..<channels {
            guard let data = buffer.floatChannelData?[channel] else { return false }
            for index in 0..<count {
                let t = Double(written + index) / sampleRate
                data[index] = Float(sin(2 * .pi * hertz * t) * envelope(t) * 0.8)
            }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        guard (try? file.write(from: buffer)) != nil else { return false }
        written += count
    }
    return true
}

/// A copy of `source` as an `.m4a` carrying title, artist, album and cover art.
private func tagged(_ source: URL, to destination: URL, artwork: Data) -> Bool {
    try? FileManager.default.removeItem(at: destination)
    func item(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, type: String? = nil) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        if let type { item.dataType = type }
        return item
    }
    var done = false, ok = false
    Task { @MainActor in
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else { done = true; return }
        session.metadata = [
            item(.commonIdentifierTitle, "Take 3" as NSString), item(.commonIdentifierArtist, "Foley Stage" as NSString),
            item(.commonIdentifierAlbumName, "Short Film" as NSString),
            item(.commonIdentifierArtwork, artwork as NSData, type: kCMMetadataBaseDataType_PNG as String),
        ]
        do { try await session.export(to: destination, as: .m4a); ok = true } catch { print("export failed: \(error)") }
        done = true
    }
    runLoop(30) { done }
    return ok
}

private func pngData(size: Int) -> Data {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        NSColor.systemOrange.setFill(); rect.fill()
        NSColor.systemIndigo.setFill(); NSBezierPath(ovalIn: rect.insetBy(dx: rect.width / 4, dy: rect.height / 4)).fill()
        return true
    }
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

@MainActor func runAudioViewerTests(in fixture: URL) {
    let folder = fixture.appendingPathComponent("Audio")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    // MARK: The reducer

    check("waveform: frames map to buckets evenly", WaveformReducer.bucket(frame: 0, totalFrames: 1000, buckets: 10) == 0
          && WaveformReducer.bucket(frame: 99, totalFrames: 1000, buckets: 10) == 0 && WaveformReducer.bucket(frame: 100, totalFrames: 1000, buckets: 10) == 1
          && WaveformReducer.bucket(frame: 999, totalFrames: 1000, buckets: 10) == 9)
    check("waveform: frames past the end land in the last bucket, before the start in the first",
          WaveformReducer.bucket(frame: 5000, totalFrames: 1000, buckets: 10) == 9 && WaveformReducer.bucket(frame: -3, totalFrames: 1000, buckets: 10) == 0)
    check("waveform: a bucket's first frame inverts the mapping, with uneven sizes", (0..<7).allSatisfy { index in
        let first = WaveformReducer.firstFrame(ofBucket: index, totalFrames: 100, buckets: 7)
        return WaveformReducer.bucket(frame: first, totalFrames: 100, buckets: 7) == index
            && (first == 0 || WaveformReducer.bucket(frame: first - 1, totalFrames: 100, buckets: 7) == index - 1)
    })
    var peaks = Array(repeating: WaveformReducer.unread, count: 4)
    // Stereo frames 0–7 of 8: bucket n holds frames 2n and 2n+1.
    let stereo: [Float] = [0.1, -0.2, 0.3, 0.0, /* b1 */ -0.5, 0.5, 0.2, 0.1, /* b2 */ 0, 0, 0, 0, /* b3 */ 0.9, -0.9, 0.4, 0.4]
    let touched = stereo.withUnsafeBufferPointer { WaveformReducer.accumulate($0, channels: 2, firstFrame: 0, totalFrames: 8, into: &peaks) }
    check("waveform: samples fold into min/max per bucket, across channels",
          peaks == [Peak(min: -0.2, max: 0.3), Peak(min: -0.5, max: 0.5), Peak(min: 0, max: 0), Peak(min: -0.9, max: 0.9)] && touched == 0...3)
    var partial = Array(repeating: WaveformReducer.unread, count: 4)
    let tail: [Float] = [0.6, -0.1]
    let tailTouched = tail.withUnsafeBufferPointer { WaveformReducer.accumulate($0, channels: 2, firstFrame: 5, totalFrames: 8, into: &partial) }
    check("waveform: a chunk mid-file touches only its bucket; the rest stay unread",
          tailTouched == 2...2 && partial[2] == Peak(min: -0.1, max: 0.6) && [0, 1, 3].allSatisfy { WaveformReducer.isUnread(partial[$0]) })
    check("waveform: merging a later chunk widens a bucket", WaveformReducer.merge(Peak(min: -0.1, max: 0.2), Peak(min: -0.4, max: 0.1)) == Peak(min: -0.4, max: 0.2)
          && WaveformReducer.merge(WaveformReducer.unread, Peak(min: -0.3, max: 0.3)) == Peak(min: -0.3, max: 0.3))
    let folded = WaveformReducer.columns(peaks, count: 2)
    check("waveform: buckets fold into fewer columns by min/max", folded == [Peak(min: -0.5, max: 0.5), Peak(min: -0.9, max: 0.9)])
    check("waveform: more columns than buckets repeat each bucket", WaveformReducer.columns(peaks, count: 8).map { $0 } ==
          [peaks[0], peaks[0], peaks[1], peaks[1], peaks[2], peaks[2], peaks[3], peaks[3]])
    check("waveform: a column of unread buckets is unread; read ones skip unread neighbours",
          WaveformReducer.isUnread(WaveformReducer.columns(partial, count: 2)[0]) && WaveformReducer.columns(partial, count: 2)[1] == partial[2])
    check("waveform: gain fills the height, capped for near-silence", abs(WaveformReducer.gain([Peak(min: -0.5, max: 0.25)]) - 1.9) < 0.001
          && WaveformReducer.gain([Peak(min: -0.001, max: 0.001)]) == 8 && WaveformReducer.gain([Peak(min: -1, max: 1)]) == 1
          && WaveformReducer.gain([WaveformReducer.unread]) == 1)
    let round = AudioWaveform(peaks: peaks, duration: 12.5, isComplete: true)
    check("waveform: the disk format round-trips", WaveformLoader.decode(WaveformLoader.encode(round)) == round
          && WaveformLoader.decode(Data("nonsense, not a waveform".utf8)) == nil)
    check("waveform: long files decode at a lower rate, in parallel", WaveformLoader.decodeRate(duration: 30) == 44100
          && WaveformLoader.decodeRate(duration: 7200) == 8000 && WaveformLoader.segmentCount(duration: 20) == 1
          && WaveformLoader.segmentCount(duration: 7200) >= min(2, ProcessInfo.processInfo.activeProcessorCount - 1))

    // MARK: The loader on a real file

    // Ten seconds: silent for the first two, then a 440 Hz tone at full level.
    let tone = folder.appendingPathComponent("Swell.wav")
    check("audio fixture: a 10 s tone is written", writeTone(tone, seconds: 10) { $0 < 2 ? 0 : 1 })
    var progressSeen = 0
    var loaded: AudioWaveform?
    var finished = false
    let loader = WaveformLoader.load(tone, progress: { _ in progressSeen += 1 }, completion: { loaded = $0; finished = true })
    check("waveform: an uncached file loads in the background", loader != nil && !finished)
    runLoop(15) { finished }
    let buckets = loaded?.peaks ?? []
    let silentPart = buckets.prefix(buckets.count / 5 - 20), loudPart = buckets.suffix(buckets.count / 2)
    check("waveform: the whole file is read", loaded?.isComplete == true && buckets.count == WaveformLoader.bucketCount
          && abs((loaded?.duration ?? 0) - 10) < 0.05 && loaded?.loadedFraction == 1)
    check("waveform: silence is flat and the tone is loud (not a flat line)",
          // A bucket spans about half a cycle of the tone, so it holds at least a peak's worth of swing.
          silentPart.allSatisfy { abs($0.max) < 0.01 && abs($0.min) < 0.01 } && loudPart.allSatisfy { $0.max - $0.min > 0.7 })
    var cachedNow = false
    let again = WaveformLoader.load(tone, progress: { _ in }, completion: { cachedNow = $0 == loaded })
    check("waveform: a second load comes from the cache, at once", again == nil && cachedNow)
    check("waveform: the cache is on disk, keyed by the file's version", WaveformLoader.cacheKey(tone).map {
        FileManager.default.fileExists(atPath: WaveformLoader.cacheDirectory.appendingPathComponent("\($0).wave").path) } == true)
    let junk = folder.appendingPathComponent("Junk.wav")
    try? Data("RIFF not really audio".utf8).write(to: junk)
    var junkDone = false, junkResult: AudioWaveform? = AudioWaveform(peaks: [], duration: 0, isComplete: false)
    WaveformLoader.load(junk, progress: { _ in }, completion: { junkResult = $0; junkDone = true })
    runLoop(10) { junkDone }
    check("waveform: a damaged file gives no waveform", junkDone && junkResult == nil)

    // Two hours (8 kHz mono PCM, 115 MB): it fills in progressively and the
    // main thread keeps running while it does.
    let long = folder.appendingPathComponent("Two Hours.wav")
    let wrote = writeTone(long, seconds: 7200, sampleRate: 8000, hertz: 220) { t in t.truncatingRemainder(dividingBy: 600) < 300 ? 1 : 0.2 }
    check("audio fixture: a two-hour file is written", wrote)
    var partials: [Double] = []
    var longResult: AudioWaveform?
    var longDone = false
    var longestGap = 0.0
    var last = Date()
    let watchdog = Timer.scheduledTimer(withTimeInterval: 0.005, repeats: true) { _ in
        let now = Date()
        longestGap = max(longestGap, now.timeIntervalSince(last))
        last = now
    }
    let started = Date()
    WaveformLoader.load(long, progress: { partials.append($0.loadedFraction) }, completion: { longResult = $0; longDone = true })
    runLoop(180) { longDone }
    watchdog.invalidate()
    let elapsed = Date().timeIntervalSince(started)
    print("INFO two-hour waveform: \(String(format: "%.2f", elapsed)) s, \(partials.count) progressive updates, longest main-thread gap \(Int(longestGap * 1000)) ms")
    check("waveform: a two-hour file finishes", longDone && longResult?.isComplete == true && abs((longResult?.duration ?? 0) - 7200) < 1)
    check("waveform: a two-hour file arrives progressively", partials.contains { $0 < 0.9 } && partials == partials.sorted())
    // Generous for a loaded machine; the INFO line above has the real figure.
    check("waveform: the main thread never stalls while it reads (gaps under 250 ms)", longestGap < 0.25)
    if let peaks = longResult?.peaks {
        // Loud for five minutes, quiet for five, twelve times over.
        // Each block's buckets, kept clear of the five-minute boundaries.
        let blocks: [Float] = (0..<24).map { block in
            let lower: Int = block * peaks.count / 24 + 5, upper: Int = (block + 1) * peaks.count / 24 - 5
            return peaks[lower..<upper].map(\.max).max() ?? 0
        }
        check("waveform: the two-hour shape is right everywhere (every segment read)",
              blocks.enumerated().allSatisfy { $0.offset % 2 == 0 ? $0.element > 0.7 : ($0.element > 0.1 && $0.element < 0.2) })
    }
    try? FileManager.default.removeItem(at: long)

    // MARK: Details

    let stereo44 = folder.appendingPathComponent("Stereo.wav")
    writeTone(stereo44, seconds: 3, channels: 2) { _ in 0.5 }
    let aac = folder.appendingPathComponent("Plain.m4a")
    check("audio fixture: an AAC file is written", writeTone(aac, seconds: 4, channels: 2, format: kAudioFormatMPEG4AAC) { _ in 0.7 })
    let take = folder.appendingPathComponent("Take 3.m4a")
    check("audio fixture: a tagged m4a with cover art", tagged(aac, to: take, artwork: pngData(size: 64)))
    func details(_ url: URL) -> (AudioDetails, Data?)? {
        var result: (AudioDetails, Data?)?, done = false
        Task { @MainActor in result = try? await AudioDetails.load(AVURLAsset(url: url)); done = true }
        runLoop(10) { done }
        return result
    }
    let pcm = details(stereo44)?.0
    check("details: PCM's depth, rate, channels and bitrate", pcm?.codec == "PCM" && pcm?.bitDepth == 16 && pcm?.sampleRate == 44100
          && pcm?.channels == 2 && pcm?.bitrate == 1_411_200 && abs((pcm?.duration ?? 0) - 3) < 0.01)
    check("details: the format line", pcm?.formatParts == ["PCM 16-bit", "44.1 kHz", "Stereo", "1.4 Mbps"])
    let tags = details(take)
    check("details: AAC, stereo, with a bitrate", tags?.0.codec == "AAC" && tags?.0.channels == 2 && (tags?.0.bitrate ?? 0) > 0
          && tags?.0.bitDepth == nil)
    check("details: title, artist, album and cover art", tags?.0.title == "Take 3" && tags?.0.artist == "Foley Stage"
          && tags?.0.album == "Short Film" && tags?.0.hasArtwork == true && (tags?.1?.count ?? 0) > 0)
    check("details: the byline joins artist and album", tags?.0.byline == "Foley Stage — Short Film")
    check("details: channel names", AudioDetails.formatChannels(1) == "Mono" && AudioDetails.formatChannels(6) == "5.1"
          && AudioDetails.formatChannels(4) == "4 channels")
    check("details: rates", AudioDetails.formatRate(48000) == "48 kHz" && AudioDetails.formatRate(22050) == "22.1 kHz"
          && AudioDetails.formatBitrate(256_000) == "256 kbps")
    if let summary = tags?.0.agentSummary(position: 1.5, playing: false, rate: 1.5, loops: true) {
        check("details: the assistant hears the tags, format and player state", summary.contains("title “Take 3”") && summary.contains("artist “Foley Stage”")
              && summary.contains("AAC") && summary.contains("Stereo") && summary.contains("paused at 0:01 (1.5 s)") && summary.contains("speed 1.5×")
              && summary.contains("loop on") && summary.contains("has cover art"))
    } else {
        check("details: the assistant hears the tags, format and player state", false)
    }

    // MARK: The pane

    let pane = AudioPane(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
    let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = pane
    pane.show(tone)
    runLoop(10) { pane.details != nil && pane.waveformView.waveform?.isComplete == true }
    check("pane: loads the file and reports its duration", abs((pane.details?.duration ?? 0) - 10) < 0.05 && pane.presentations == 1
          && pane.status(name: "Swell.wav") == "Swell.wav · 0:10 · PCM 16-bit · 44.1 kHz · Mono · 706 kbps · \(ByteCountFormatter.string(fromByteCount: pane.details?.bytes ?? 0, countStyle: .file))")
    pane.layoutSubtreeIfNeeded()
    check("pane: the waveform is large and the transport beneath it", pane.waveformView.frame.height >= 200
          && pane.waveformView.frame.width > 800 && !pane.waveformView.isHidden)
    // Drawn: the silent first fifth is a thin line, the tone fills the height.
    pane.waveformView.display()
    if let rep = pane.waveformView.bitmapImageRepForCachingDisplay(in: pane.waveformView.bounds) {
        pane.waveformView.cacheDisplay(in: pane.waveformView.bounds, to: rep)
        let area = pane.waveformView.area
        func ink(atX x: CGFloat) -> Int {
            let scale = CGFloat(rep.pixelsWide) / pane.waveformView.bounds.width
            let column = Int(x * scale)
            return (0..<rep.pixelsHigh).filter { (rep.colorAt(x: column, y: $0)?.alphaComponent ?? 0) > 0.2 }.count
        }
        let quiet = ink(atX: area.minX + area.width * 0.1), loud = ink(atX: area.minX + area.width * 0.7)
        let scale = CGFloat(rep.pixelsHigh) / pane.waveformView.bounds.height
        check("pane: the drawn waveform isn't flat (silence thin, tone tall)", loud > quiet * 5 && CGFloat(loud) > area.height * scale * 0.8)
    } else {
        check("pane: the drawn waveform isn't flat (silence thin, tone tall)", false)
    }
    pane.seek(to: 6)
    runLoop(3) { abs(pane.currentTime - 6) < 0.01 }
    check("pane: seeks", abs(pane.currentTime - 6) < 0.01 && abs(pane.waveformView.position - 6) < 0.01)
    func press(_ characters: String, _ code: UInt16, shift: Bool = false) {
        pane.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: characters,
                                            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }
    press("\u{F702}", 123)
    runLoop(3) { abs(pane.currentTime - 1) < 0.01 }
    check("pane: ← goes back 5 s", abs(pane.currentTime - 1) < 0.01)
    press("\u{F703}", 124, shift: true)
    runLoop(3) { abs(pane.currentTime - 2) < 0.01 }
    check("pane: ⇧→ goes ahead 1 s", abs(pane.currentTime - 2) < 0.01)
    press(" ", 49)
    runLoop(2) { pane.isPlaying }
    check("pane: space plays", pane.isPlaying)
    pane.setRate(1.5)
    check("pane: the speed changes while playing", pane.player.rate == 1.5 && pane.rate == 1.5)
    press(" ", 49)
    check("pane: space pauses", !pane.isPlaying)
    pane.setRate(1)
    let wasLooping = pane.loops
    pane.toggleLoop()
    check("pane: loop toggles", pane.loops != wasLooping)
    pane.toggleLoop()
    check("pane: the assistant summary names the file's state", pane.agentSummary?.contains("Player: paused") == true
          && pane.agentSummary?.contains("Mono") == true)

    // Reading the file (as the waveform and the player do) isn't a change; rewriting it is.
    _ = try? Data(contentsOf: tone)
    _ = FileHandle(forReadingAtPath: tone.path)?.readData(ofLength: 4096)
    runLoop(1.5)
    check("pane: reading the file doesn't reload it", pane.presentations == 1)
    // Saved as editors do: written beside it, then swapped in.
    let replacement = folder.appendingPathComponent("Swell-new.wav")
    writeTone(replacement, seconds: 4) { _ in 1 }
    _ = try? FileManager.default.replaceItemAt(tone, withItemAt: replacement)
    runLoop(10) { pane.presentations > 1 && abs((pane.details?.duration ?? 0) - 4) < 0.05 }
    check("pane: a file rewritten on disk reloads once, with its new length", pane.presentations == 2 && abs((pane.details?.duration ?? 0) - 4) < 0.05)
    runLoop(10) { pane.waveformView.waveform?.isComplete == true }
    check("pane: the rewritten file gets a fresh waveform (no stale cache)",
          pane.waveformView.waveform.map { abs($0.duration - 4) < 0.05 && ($0.peaks.prefix(1000).map(\.max).max() ?? 0) > 0.7 } == true)

    pane.show(take)
    runLoop(10) { pane.details?.title != nil && !pane.subviews.isEmpty }
    runLoop(2)
    check("pane: a tagged file shows its title and cover art", pane.details?.title == "Take 3"
          && pane.subviews.contains { stack in (stack as? NSStackView)?.views.contains { ($0 as? NSImageView)?.image != nil && !$0.isHidden } == true })
    pane.togglePlay()
    runLoop(2) { pane.isPlaying }
    pane.suspend()
    check("pane: suspending stops playback and lets go of the file", !pane.isPlaying && pane.player.currentItem == nil && pane.url == nil)

    pane.show(junk)
    runLoop(10) { pane.failed }
    check("pane: a damaged file shows its error", pane.failed && pane.details == nil)
    pane.suspend()
    window.close()

    // MARK: In a window: tabs, focus, playback stopping

    let note = folder.appendingPathComponent("Notes.md")
    try? "# Sounds\n".write(to: note, atomically: true, encoding: .utf8)
    let controller = EditorWindowController(documents: [Document(url: stereo44)], app: nil)
    func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }
    let preview = all(controller.window!.contentView!).first { $0 is FilePreview } as? FilePreview
    runLoop(10) { preview?.audio.details != nil }
    check("tab: an audio file opens in the audio viewer, not the video player", preview?.audio.isHidden == false && preview?.video.isHidden == true
          && preview?.audio.url?.lastPathComponent == "Stereo.wav")
    preview?.audio.togglePlay()
    runLoop(2) { preview?.audio.isPlaying == true }
    check("tab: it plays", preview?.audio.isPlaying == true)
    controller.open(url: note, forceNewTab: true)
    runLoop(0.5)
    check("tab: switching to another tab stops it", preview?.audio.isPlaying == false && preview?.audio.player.currentItem == nil)
    controller.open(url: stereo44, forceNewTab: true)
    runLoop(10) { preview?.audio.details != nil }
    preview?.audio.togglePlay()
    runLoop(2) { preview?.audio.isPlaying == true }
    controller.closeTab(at: 0)
    runLoop(0.5)
    check("tab: closing the tab stops it", preview?.audio.isPlaying == false)
    controller.window?.close()

    // MARK: The assistant's media

    check("media: audio by extension and MIME", AgentMedia.kind(ofExtension: "WAV") == .audio && AgentMedia.kind(ofExtension: "opus") == .audio
          && AgentMedia.kind(ofMIME: "audio/mpeg") == .audio && AgentMedia.kind(ofExtension: "mp4") == .video)
    let said = "Here's the cleaned take: `Audio/Take 3.m4a`, and the score at https://cdn.example.com/music/theme.mp3."
    let found = AgentMediaParser.references(inText: said, directory: fixture)
    check("media: an agent's audio paths and URLs become playable tiles", Set(found.map(\.url.lastPathComponent)) == ["Take 3.m4a", "theme.mp3"]
          && found.allSatisfy { $0.kind == .audio })
    let speech = Data("fake wav bytes".utf8).base64EncodedString()
    let fromTool = AgentMediaParser.references(inToolResult: [["type": "audio", "data": speech, "mimeType": "audio/wav"]], directory: fixture,
                                               cache: folder.appendingPathComponent("cache"))
    check("media: an MCP audio block is saved and shown", fromTool.count == 1 && fromTool.first?.kind == .audio
          && fromTool.first?.url.pathExtension == "wav")
    var tile: CGImage?
    var tileDone = false
    Task { @MainActor in tile = await AgentMediaLoader.shared.thumbnail(AgentMedia(url: take, kind: .audio), pixels: 128); tileDone = true }
    runLoop(10) { tileDone }
    check("media: an audio tile shows its cover art", tile != nil && (tile?.width ?? 0) <= 128)
    check("context: an audio tab carries its details for the assistant",
          AgentContext(kind: .audio, title: "Take 3.m4a", fileURL: take, workingDirectory: fixture, details: "Audio: …").details == "Audio: …")
}
