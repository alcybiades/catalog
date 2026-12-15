import SwiftUI
import AVKit
import CatalogCore

/// Movies: an inline `AVPlayerViewController` (scrubbing, playback speed,
/// full screen, AirPlay; Picture in Picture where the system offers it),
/// with a line of facts under it. Opens paused. Replaced on disk, it
/// reloads at the same time; it stops when the viewer goes away.
struct VideoViewer: FileViewer {
    static let identifier = "video"
    static let kinds: Set<FileKind> = [.video]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(VideoFileView(file: file))
    }
}

struct VideoFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var watcher: FileVersionWatcher
    @State private var player = AVPlayer()
    @State private var info: VideoInfo?
    @State private var failure: String?

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if let failure {
                ContentUnavailableView("Can’t Play This Video", systemImage: "film", description: Text(failure))
            } else {
                PlayerControllerView(player: player)
                    .aspectRatio(info?.aspect ?? 16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("video.viewer")
                if let info {
                    ViewerMetadataLine(parts: info.parts + [ViewerFormat.size(of: file.url)])
                        .padding(.horizontal, 20)
                }
            }
            Spacer(minLength: 0)
        }
        .watching(watcher)
        .task(id: watcher.version) { await load() }
        .onAppear { MediaSession.activate() }
        .onDisappear {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    private func load() async {
        let asset = AVURLAsset(url: file.url)
        do {
            let loaded = try await VideoInfo.load(asset)
            guard !Task.isCancelled else { return }
            let time = player.currentItem?.currentTime()
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            if let time, time.seconds > 0 { await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
            info = loaded
            failure = nil
        } catch {
            failure = (error as NSError).localizedFailureReason ?? error.localizedDescription
        }
    }
}

/// Duration, picture size, frame rate and codecs, loaded asynchronously.
struct VideoInfo: Equatable {
    var duration: Double
    var size: CGSize
    var frameRate: Float
    var codecs: [String]

    var aspect: CGFloat { size.width > 0 && size.height > 0 ? size.width / size.height : 16 / 9 }

    var parts: [String] {
        var parts = [ViewerFormat.duration(duration)]
        if size.width > 0 { parts.append("\(Int(size.width)) × \(Int(size.height))") }
        if frameRate > 0 { parts.append(String(format: frameRate.rounded() == frameRate ? "%.0f fps" : "%.2f fps", frameRate)) }
        parts += codecs
        return parts
    }

    static func load(_ asset: AVURLAsset) async throws -> VideoInfo {
        let (duration, tracks, playable) = try await asset.load(.duration, .tracks, .isPlayable)
        guard playable else { throw CocoaError(.fileReadCorruptFile) }
        var size = CGSize.zero, rate: Float = 0
        var codecs: [String] = []
        for track in tracks {
            let (descriptions, natural, transform, fps) = try await track.load(.formatDescriptions, .naturalSize, .preferredTransform, .nominalFrameRate)
            if track.mediaType == .video, size == .zero {
                let rect = CGRect(origin: .zero, size: natural).applying(transform)
                size = CGSize(width: abs(rect.width), height: abs(rect.height))
                rate = fps
            }
            if track.mediaType == .video || track.mediaType == .audio, let first = descriptions.first {
                let name = ViewerFormat.fourCC(CMFormatDescriptionGetMediaSubType(first))
                if !name.isEmpty, !codecs.contains(name) { codecs.append(name) }
            }
        }
        return VideoInfo(duration: duration.seconds, size: size, frameRate: rate, codecs: codecs)
    }
}

struct PlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .black
        controller.speeds = [AVPlaybackSpeed(rate: 0.5, localizedName: "0.5×"), AVPlaybackSpeed(rate: 1, localizedName: "1×"),
                             AVPlaybackSpeed(rate: 1.25, localizedName: "1.25×"), AVPlaybackSpeed(rate: 1.5, localizedName: "1.5×"),
                             AVPlaybackSpeed(rate: 2, localizedName: "2×")]
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

/// Media plays through the speaker even with the ring switch on silent,
/// like Photos and Files.
enum MediaSession {
    static func activate() {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .moviePlayback)
        }
    }
}
