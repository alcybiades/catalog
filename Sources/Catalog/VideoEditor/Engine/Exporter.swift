import AVFoundation

/// What an export writes: codec, container and frame size.
struct ExportPreset: Codable, Hashable, Sendable {
    enum Codec: String, Codable, Sendable, CaseIterable { case h264, hevc, proRes422 }
    enum Container: String, Codable, Sendable, CaseIterable { case mp4, mov }
    /// The output height (width follows the project's aspect), or the project's own size.
    enum Resolution: String, Codable, Sendable, CaseIterable { case project, p2160, p1080, p720 }

    var codec: Codec
    var container: Container
    var resolution: Resolution

    init(codec: Codec = .h264, container: Container = .mp4, resolution: Resolution = .project) {
        self.codec = codec
        self.container = container
        self.resolution = resolution
    }

    /// Every valid combination, for menus: ProRes only goes in a mov.
    static let all: [ExportPreset] = Codec.allCases.flatMap { codec in
        Container.allCases.filter { codec != .proRes422 || $0 == .mov }.flatMap { container in
            Resolution.allCases.map { ExportPreset(codec: codec, container: container, resolution: $0) }
        }
    }

    var isValid: Bool { codec != .proRes422 || container == .mov }
    var fileType: AVFileType { container == .mp4 ? .mp4 : .mov }
    var fileExtension: String { container.rawValue }

    /// The built-in preset doing the encoding. The frame size comes from
    /// the video composition, so these are the size-agnostic ones.
    var sessionPreset: String {
        switch codec {
        case .h264: AVAssetExportPresetHighestQuality
        case .hevc: AVAssetExportPresetHEVCHighestQuality
        case .proRes422: AVAssetExportPresetAppleProRes422LPCM
        }
    }

    /// The frame size for a project: its own, or the chosen height at its
    /// aspect ratio (widths rounded to even, as encoders need).
    func renderSize(for settings: Settings) -> CGSize {
        let height: Int
        switch resolution {
        case .project: return settings.renderSize
        case .p2160: height = 2160
        case .p1080: height = 1080
        case .p720: height = 720
        }
        let width = Int((Double(settings.width) * Double(height) / Double(settings.height) / 2).rounded()) * 2
        return CGSize(width: max(2, width), height: height)
    }
}

enum ExportError: Error, LocalizedError, Equatable {
    case invalidPreset(String)
    case cannotExport(String)

    var errorDescription: String? {
        switch self {
        case .invalidPreset(let reason), .cannotExport(let reason): reason
        }
    }
}

/// Writes a built composition to a movie with the same composition, video
/// composition and audio mix as playback, so the file matches the viewer.
enum Exporter {
    /// Exports, yielding progress 0–1 and finishing when the file is in
    /// place. The movie is written beside `url` and moved over it only when
    /// complete; cancelling the iterating task stops the export and leaves
    /// `url` untouched.
    static func export(_ built: BuiltComposition, preset: ExportPreset, to url: URL) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(built, preset: preset, to: url) { continuation.yield($0) }
                    continuation.yield(1)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func run(_ built: BuiltComposition, preset: ExportPreset, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard preset.isValid else { throw ExportError.invalidPreset("ProRes exports go in a .mov file") }
        guard built.duration > .zero else { throw ExportError.cannotExport("the timeline is empty") }
        let built = built.resized(to: preset.renderSize(for: built.project.settings))
        guard let session = AVAssetExportSession(asset: built.composition, presetName: preset.sessionPreset) else {
            throw ExportError.cannotExport("this Mac can't encode \(preset.codec.rawValue)")
        }
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        let partial = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).\(UUID().uuidString).\(preset.fileExtension)")
        defer { try? FileManager.default.removeItem(at: partial) }
        let states = session.states(updateInterval: 0.1)
        let watcher = Task {
            for await state in states {
                if case .exporting(let fraction) = state { progress(min(0.99, fraction.fractionCompleted)) }
            }
        }
        defer { watcher.cancel() }
        try await session.export(to: partial, as: preset.fileType)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: url)
        }
    }
}
