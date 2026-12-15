import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The export settings and progress behind the export sheet.
@MainActor @Observable
final class ExportModel {
    enum Phase: Equatable {
        case setup
        case exporting(progress: Double)
        case done(URL, seconds: Double)
        case failed(String)
    }

    let session: EditorSession
    var container: ExportPreset.Container = .mp4 {
        didSet {
            if container == .mp4, codec == .proRes422 { codec = .h264 }
            destination = destination.deletingPathExtension().appendingPathExtension(container.rawValue)
        }
    }
    var codec: ExportPreset.Codec = .h264 { didSet { if codec == .proRes422 { container = .mov } } }
    var resolution: ExportPreset.Resolution = .project
    var destination: URL
    private(set) var phase = Phase.setup
    private var task: Task<Void, Never>?
    private var started = Date()

    init(session: EditorSession, name: String, folder: URL?) {
        self.session = session
        let directory = folder ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
        destination = directory.appendingPathComponent(name).appendingPathExtension("mp4")
    }

    var preset: ExportPreset { ExportPreset(codec: codec, container: container, resolution: resolution) }
    var seconds: Double { session.project.settings.fps.seconds(ofFrame: session.project.duration) }
    var size: CGSize { preset.renderSize(for: session.project.settings) }

    /// Roughly how big the file will be and how long it takes, from typical
    /// bit rates (H.264 ~0.13, HEVC ~0.08 bits per pixel per frame; ProRes
    /// 422 147 Mbit/s at 1080p30) and this Mac's encoders (several times
    /// real time at 1080p).
    static func estimate(seconds: Double, size: CGSize, fps: Double, codec: ExportPreset.Codec) -> (bytes: Double, seconds: Double) {
        let pixels = Double(size.width * size.height)
        let videoBits: Double
        let speed: Double
        switch codec {
        case .h264: videoBits = pixels * fps * 0.13; speed = 6
        case .hevc: videoBits = pixels * fps * 0.08; speed = 4
        case .proRes422: videoBits = 147_000_000 * pixels / (1920 * 1080) * fps / 30; speed = 5
        }
        let audioBits = codec == .proRes422 ? 2_304_000.0 : 256_000
        let scale = pixels * fps / (1920 * 1080 * 30)
        return ((videoBits + audioBits) * seconds / 8, max(1, seconds * scale / speed))
    }

    var estimateText: String {
        let estimate = Self.estimate(seconds: seconds, size: size, fps: session.project.settings.fps.framesPerSecond, codec: codec)
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(estimate.bytes), countStyle: .file)
        return "\(Int(size.width))×\(Int(size.height)), \(Self.duration(seconds)) · about \(bytes), \(Self.duration(estimate.seconds)) to export"
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60) min \(total % 60) s" : "\(max(1, total)) s"
    }

    var remainingText: String? {
        guard case .exporting(let progress) = phase, progress > 0.03 else { return nil }
        let elapsed = Date().timeIntervalSince(started)
        return "About \(Self.duration(elapsed / progress - elapsed)) left"
    }

    func start() {
        guard task == nil else { return }
        session.transport?.pause()
        let built = session.composition
        let preset = self.preset, destination = self.destination
        phase = .exporting(progress: 0)
        started = Date()
        EditorLog.shared.log("export", "start path=\(destination.path)")
        task = Task { [weak self] in
            do {
                for try await progress in Exporter.export(built, preset: preset, to: destination) {
                    self?.phase = .exporting(progress: progress)
                }
                guard let self else { return }
                let elapsed = Date().timeIntervalSince(self.started)
                self.phase = .done(destination, seconds: elapsed)
                EditorLog.shared.log("export", "done ms=\(EditorLog.ms(elapsed)) path=\(destination.path)")
            } catch {
                guard let self else { return }
                self.phase = Task.isCancelled || error is CancellationError ? .setup : .failed(error.localizedDescription)
                EditorLog.shared.log("export", "failed \(error.localizedDescription)")
            }
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .exporting = phase { phase = .setup }
    }
}

/// The export sheet: format, codec, resolution and destination, an
/// estimate, then progress with Cancel, and Reveal in Finder at the end.
final class ExportSheetController: NSWindowController {
    let model: ExportModel
    var onClose: (() -> Void)?
    /// "Open in Resolve / Final Cut Pro" from the sheet: the window swaps it for the handoff sheet.
    var onHandoff: ((ProApp) -> Void)?

    init(session: EditorSession, name: String, folder: URL?) {
        model = ExportModel(session: session, name: name, folder: folder)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
        super.init(window: panel)
        let view = ExportView(model: model, chooseDestination: { [weak self] in self?.chooseDestination() },
                              close: { [weak self] in self?.dismiss() },
                              handoff: { [weak self] app in self?.onHandoff?(app) })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.appearance = Theme.palette.appearance
        host.view.layoutSubtreeIfNeeded()
        let size = host.view.fittingSize
        panel.setContentSize(NSSize(width: 460, height: max(size.height, 300)))
    }
    required init?(coder: NSCoder) { fatalError() }

    func cancel() { model.cancel() }

    func dismiss() {
        model.cancel()
        onClose?()
    }

    private func chooseDestination() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [model.container == .mp4 ? .mpeg4Movie : .quickTimeMovie]
        panel.nameFieldStringValue = model.destination.lastPathComponent
        panel.directoryURL = model.destination.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.model.destination = url
        }
    }
}

private struct ExportView: View {
    @Bindable var model: ExportModel
    let chooseDestination: () -> Void
    let close: () -> Void
    let handoff: (ProApp) -> Void

    private var busy: Bool { if case .exporting = model.phase { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Video").font(.system(size: 15, weight: .semibold))
            Form {
                Picker("Format", selection: $model.container) {
                    Text("MPEG-4 (.mp4)").tag(ExportPreset.Container.mp4)
                    Text("QuickTime (.mov)").tag(ExportPreset.Container.mov)
                }
                Picker("Codec", selection: $model.codec) {
                    Text("H.264").tag(ExportPreset.Codec.h264)
                    Text("HEVC (H.265)").tag(ExportPreset.Codec.hevc)
                    Text("Apple ProRes 422").tag(ExportPreset.Codec.proRes422)
                }
                Picker("Resolution", selection: $model.resolution) {
                    let project = model.session.project.settings
                    Text(verbatim: "Project (\(project.width)×\(project.height))").tag(ExportPreset.Resolution.project)
                    Text("2160p").tag(ExportPreset.Resolution.p2160)
                    Text("1080p").tag(ExportPreset.Resolution.p1080)
                    Text("720p").tag(ExportPreset.Resolution.p720)
                }
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(model.destination.path(percentEncoded: false))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 230, alignment: .leading)
                        Button("Choose…", action: chooseDestination)
                    }
                }
            }
            .formStyle(.columns)
            .disabled(busy)
            Text(model.estimateText).font(.system(size: 11.5)).foregroundStyle(.secondary)
            status
            HStack {
                if case .setup = model.phase {
                    // Finishing that needs a pro tool: hand the edit itself over, not a movie.
                    Menu("Open in…") {
                        Button("DaVinci Resolve…") { handoff(.resolve) }
                        Button("Final Cut Pro…") { handoff(.finalCutPro) }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Send the timeline itself (FCPXML) to DaVinci Resolve or Final Cut Pro instead of a movie")
                }
                Spacer()
                switch model.phase {
                case .exporting:
                    Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                case .done(let url, _):
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                default:
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button("Export") { model.start() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .setup:
            EmptyView()
        case .exporting(let progress):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: progress)
                Text(model.remainingText ?? "Exporting… \(Int(progress * 100))%").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        case .done(let url, let seconds):
            Label("Exported \(url.lastPathComponent) in \(ExportModel.duration(seconds)).", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.system(size: 12))
        case .failed(let message):
            Label("Export failed: \(message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.system(size: 12))
        }
    }
}
