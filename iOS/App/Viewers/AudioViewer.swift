import SwiftUI
import AVFoundation
import CatalogCore

/// Sound files: artwork and tags, a waveform (decoded off the main thread
/// at a low sample rate and cached on disk by path, size and date) to tap
/// or drag through, play / pause, ±15 s, speed and loop. Playback stops
/// when the viewer goes away; a file replaced on disk reloads at the same
/// time.
struct AudioViewer: FileViewer {
    static let identifier = "audio"
    static let kinds: Set<FileKind> = [.audio]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(AudioFileView(file: file))
    }
}

struct AudioFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var watcher: FileVersionWatcher
    @State private var audio = AudioPlayback()
    @State private var info: AudioInfo?
    @State private var peaks: [Float]?
    @State private var failure: String?

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView("Can’t Play This Sound", systemImage: "waveform", description: Text(failure))
            } else {
                content
            }
        }
        .watching(watcher)
        .task(id: watcher.version) { await load() }
        .onAppear { MediaSession.activate() }
        .onDisappear { audio.stop() }
    }

    private var content: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            artwork
            VStack(spacing: 4) {
                Text(info?.title ?? file.url.deletingPathExtension().lastPathComponent)
                    .font(theme.interface(.title3, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if let subtitle = info?.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(theme.interface(.callout)).foregroundStyle(theme.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal)
            VStack(spacing: 6) {
                WaveformView(peaks: peaks, progress: audio.duration > 0 ? audio.currentTime / audio.duration : 0) { fraction in
                    audio.seek(to: fraction * audio.duration)
                }
                .frame(height: 72)
                .accessibilityIdentifier("audio.waveform")
                HStack {
                    Text(ViewerFormat.duration(audio.currentTime))
                    Spacer()
                    Text("-" + ViewerFormat.duration(max(0, audio.duration - audio.currentTime)))
                }
                .font(theme.interface(.caption)).monospacedDigit().foregroundStyle(theme.secondary)
            }
            .padding(.horizontal, 24)
            transport
            if let info {
                ViewerMetadataLine(parts: info.parts + [ViewerFormat.size(of: file.url)]).padding(.horizontal, 20)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audio.viewer")
    }

    @ViewBuilder
    private var artwork: some View {
        let side: CGFloat = 200
        Group {
            if let image = info?.artwork {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [theme.accent.opacity(0.55), theme.accent.opacity(0.2)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "waveform").font(.system(size: 64, weight: .light)).foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .accessibilityHidden(true)
    }

    private var transport: some View {
        HStack(spacing: 22) {
            Menu {
                Picker("Speed", selection: Binding(get: { audio.rate }, set: { audio.setRate($0) })) {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { Text(Self.rateLabel($0)).tag($0) }
                }
            } label: {
                Text(Self.rateLabel(audio.rate)).font(theme.interface(.callout, weight: .semibold)).frame(width: 44)
            }
            .accessibilityLabel("Speed")
            .accessibilityIdentifier("audio.rate")
            Button { audio.skip(-15) } label: { Image(systemName: "gobackward.15").font(.title2) }
                .accessibilityLabel("Back 15 seconds")
            Button { audio.toggle() } label: {
                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30))
                    .frame(width: 66, height: 66)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glass)
            .clipShape(Circle())
            .accessibilityLabel(audio.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("audio.play")
            Button { audio.skip(15) } label: { Image(systemName: "goforward.15").font(.title2) }
                .accessibilityLabel("Forward 15 seconds")
            Button { audio.setLooping(!audio.looping) } label: {
                Image(systemName: "repeat").font(.title3).frame(width: 44)
                    .foregroundStyle(audio.looping ? theme.accent : theme.secondary)
            }
            .accessibilityLabel(audio.looping ? "Loop On" : "Loop Off")
            .accessibilityIdentifier("audio.loop")
        }
        .foregroundStyle(theme.foreground)
        .disabled(audio.duration == 0)
    }

    static func rateLabel(_ rate: Float) -> String {
        (rate == rate.rounded() ? String(format: "%.0f", rate) : String(format: "%g", rate)) + "×"
    }

    private func load() async {
        let url = file.url
        do {
            try audio.open(url)
            failure = nil
        } catch {
            failure = "The file may be damaged or in a format iOS can’t play."
            return
        }
        info = await AudioInfo.load(AVURLAsset(url: url))
        peaks = await WaveformCache.shared.peaks(for: url)
    }
}

/// The player: `AVAudioPlayer` with rate and looping, and the playhead
/// sampled while playing.
@MainActor @Observable
final class AudioPlayback: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Float = 1
    private(set) var looping = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var timer: Timer?

    func open(_ url: URL) throws {
        let resume = player.map { (time: $0.currentTime, playing: $0.isPlaying) }
        player?.stop()
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.rate = rate
        player.numberOfLoops = looping ? -1 : 0
        player.delegate = self
        player.prepareToPlay()
        self.player = player
        duration = player.duration
        if let resume {
            player.currentTime = min(resume.time, player.duration)
            if resume.playing { player.play() }
        }
        sync()
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { player.play() }
        sync()
    }

    func stop() {
        player?.stop()
        sync()
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        player.currentTime = min(max(0, seconds), player.duration)
        sync()
    }

    func skip(_ seconds: Double) { seek(to: (player?.currentTime ?? 0) + seconds) }

    func setRate(_ rate: Float) {
        self.rate = rate
        player?.rate = rate
    }

    func setLooping(_ on: Bool) {
        looping = on
        player?.numberOfLoops = on ? -1 : 0
    }

    private func sync() {
        isPlaying = player?.isPlaying ?? false
        currentTime = player?.currentTime ?? 0
        if isPlaying, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync() }
            }
        } else if !isPlaying {
            timer?.invalidate()
            timer = nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.player?.currentTime = 0
            self.sync()
        }
    }
}

/// Tags, artwork and format.
struct AudioInfo {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: UIImage?
    var parts: [String] = []

    var subtitle: String { [artist, album].compactMap { $0 }.joined(separator: " — ") }

    static func load(_ asset: AVURLAsset) async -> AudioInfo {
        var info = AudioInfo()
        if let metadata = try? await asset.load(.commonMetadata) {
            func string(_ key: AVMetadataKey) async -> String? {
                guard let item = AVMetadataItem.metadataItems(from: metadata, withKey: key, keySpace: .common).first else { return nil }
                return try? await item.load(.stringValue)
            }
            info.title = await string(.commonKeyTitle)
            info.artist = await string(.commonKeyArtist)
            info.album = await string(.commonKeyAlbumName)
            if let item = AVMetadataItem.metadataItems(from: metadata, withKey: AVMetadataKey.commonKeyArtwork, keySpace: .common).first,
               let data = try? await item.load(.dataValue) {
                info.artwork = UIImage(data: data)
            }
        }
        if let duration = try? await asset.load(.duration) { info.parts.append(ViewerFormat.duration(duration.seconds)) }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first,
           let (descriptions, bitrate) = try? await track.load(.formatDescriptions, .estimatedDataRate),
           let description = descriptions.first {
            let name = ViewerFormat.fourCC(CMFormatDescriptionGetMediaSubType(description))
            if !name.isEmpty { info.parts.append(name) }
            if let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                if basic.mSampleRate > 0 { info.parts.append(String(format: "%g kHz", basic.mSampleRate / 1000)) }
                switch basic.mChannelsPerFrame {
                case 1: info.parts.append("mono")
                case 2: info.parts.append("stereo")
                case let n where n > 2: info.parts.append("\(n) channels")
                default: break
                }
            }
            if bitrate > 0 { info.parts.append("\(Int((bitrate / 1000).rounded())) kbps") }
        }
        return info
    }
}

// MARK: - Waveform

/// Bars of peak level; the played part in the accent colour. Tap or drag
/// to move the playhead.
struct WaveformView: View {
    let peaks: [Float]?
    let progress: Double
    let onScrub: (Double) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                guard let peaks, !peaks.isEmpty else {
                    context.fill(Path(CGRect(x: 0, y: size.height / 2 - 0.5, width: size.width, height: 1)), with: .color(theme.dim))
                    return
                }
                let bars = max(1, Int(size.width / 3))
                let barWidth = size.width / CGFloat(bars)
                let played = CGFloat(progress) * size.width
                for bar in 0..<bars {
                    // The loudest peak in this bar's share of the buckets.
                    let from = bar * peaks.count / bars, to = max(from + 1, (bar + 1) * peaks.count / bars)
                    let level = CGFloat(peaks[from..<min(to, peaks.count)].max() ?? 0)
                    let height = max(2, level * size.height)
                    let rect = CGRect(x: CGFloat(bar) * barWidth + 0.5, y: (size.height - height) / 2, width: max(1, barWidth - 1), height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(rect.midX <= played ? theme.accent : theme.dim))
                }
                context.fill(Path(CGRect(x: played - 1, y: 0, width: 2, height: size.height)), with: .color(theme.foreground.opacity(0.8)))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                onScrub(min(max(0, value.location.x / max(1, geometry.size.width)), 1))
            })
        }
        .accessibilityElement()
        .accessibilityLabel("Waveform")
        .accessibilityValue("\(Int(progress * 100)) percent")
        .accessibilityAdjustableAction { direction in
            onScrub(min(max(0, progress + (direction == .increment ? 0.05 : -0.05)), 1))
        }
    }
}

/// Folds a stream of samples into a fixed number of peak buckets.
struct WaveformReducer {
    let buckets: Int
    let expectedFrames: Int
    private(set) var peaks: [Float]
    private var frame = 0

    init(buckets: Int, expectedFrames: Int) {
        self.buckets = max(1, buckets)
        self.expectedFrames = max(1, expectedFrames)
        peaks = [Float](repeating: 0, count: max(1, buckets))
    }

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        for sample in samples {
            let bucket = min(buckets - 1, frame * buckets / expectedFrames)
            let level = abs(sample)
            if level > peaks[bucket] { peaks[bucket] = level }
            frame += 1
        }
    }

    /// Peaks scaled so the loudest is 1 (silence stays 0). If the stream
    /// ended early (a duration estimate too long), the filled part is
    /// stretched over all buckets.
    func finished() -> [Float] {
        var result = peaks
        let filled = min(buckets, max(1, (frame * buckets + expectedFrames - 1) / expectedFrames))
        if filled < buckets {
            result = (0..<buckets).map { peaks[$0 * filled / buckets] }
        }
        let loudest = result.max() ?? 0
        return loudest > 0 ? result.map { $0 / loudest } : result
    }
}

/// Computes and caches waveforms: in memory, and on disk in Caches keyed
/// by the file's path, size and modification date.
actor WaveformCache {
    static let shared = WaveformCache()
    static let buckets = 600
    private var memory: [String: [Float]] = [:]

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Waveforms-v1", isDirectory: true)
    }

    static func key(for url: URL) -> String? {
        guard let version = FileVersion.of(url) else { return nil }
        let raw = "\(url.standardizedFileURL.path)|\(version.size ?? 0)|\(version.modified?.timeIntervalSince1970 ?? 0)"
        // FNV-1a, for a short file name.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in raw.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        return String(hash, radix: 16)
    }

    func peaks(for url: URL) async -> [Float]? {
        guard let key = Self.key(for: url) else { return nil }
        if let cached = memory[key] { return cached }
        let file = Self.directory.appendingPathComponent(key + ".peaks")
        if let data = try? Data(contentsOf: file), data.count == Self.buckets * 4 {
            let peaks = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            memory[key] = peaks
            return peaks
        }
        guard let peaks = await Task.detached(priority: .utility, operation: { await Self.compute(url, buckets: Self.buckets) }).value else { return nil }
        memory[key] = peaks
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? peaks.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: file, options: .atomic)
        return peaks
    }

    /// Decodes the first audio track as mono floats at 8 kHz (plenty for
    /// a picture, and quick) and reduces it to `buckets` peaks.
    nonisolated static func compute(_ url: URL, buckets: Int) async -> [Float]? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let sampleRate = 8000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var reducer = WaveformReducer(buckets: buckets, expectedFrames: Int(max(duration, 0.01) * sampleRate))
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return nil }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if samples.count < count { samples = [Float](repeating: 0, count: count) }
            // Copied out, since a block buffer needn't be contiguous.
            let status = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: raw.baseAddress!)
            }
            guard status == noErr else { continue }
            samples.withUnsafeBufferPointer { reducer.add(UnsafeBufferPointer(rebasing: $0[0..<count])) }
        }
        guard reader.status == .completed else { return nil }
        return reducer.finished()
    }
}
