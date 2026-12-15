import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The settings, report and progress behind the "Open in…" sheet.
@MainActor @Observable
final class HandoffModel {
    enum Phase: Equatable {
        case setup
        case working(progress: Double)
        case done(file: URL, opened: ProHandoff.Opened)
        case failed(String)
    }

    let session: EditorSession
    let name: String
    /// Nil writes the file only.
    var app: ProApp?
    var destination: URL
    var collectMedia = false
    private(set) var phase = Phase.setup
    private(set) var report: InterchangeReport
    private var task: Task<Void, Never>?

    init(session: EditorSession, name: String, app: ProApp?, folder: URL?) {
        self.session = session
        self.name = name
        self.app = app
        destination = ProHandoff.defaultDestination(name: name, projectFile: session.fileURL, folder: folder)
        report = ProHandoff.preview(session.project, name: name)
    }

    var title: String { app.map { "Open in \($0.displayName)" } ?? "Export Timeline" }
    var installed: Bool { app?.location != nil }
    var replacesFile: Bool { FileManager.default.fileExists(atPath: destination.path) }

    /// What pressing the button will do, said plainly.
    var plan: String {
        let file = destination.lastPathComponent
        guard let app else { return "Saves the timeline as FCPXML 1.10, which DaVinci Resolve and Final Cut Pro both import." }
        guard installed else { return "\(app.displayName) isn't installed on this Mac. Catalog saves the timeline and shows it in Finder." }
        if app.opensFilesDirectly { return "Saves the timeline as FCPXML and opens it in \(app.displayName). " + app.nextStep(file: file) }
        return "Resolve can't be handed a timeline file directly, so Catalog saves it, opens Resolve and shows the file in Finder. "
            + app.nextStep(file: file)
    }

    var actionTitle: String {
        guard let app else { return "Export" }
        return installed ? "Export and Open \(app == .resolve ? "Resolve" : "Final Cut Pro")" : "Export"
    }

    func start() {
        guard task == nil else { return }
        session.transport?.pause()
        let project = session.project, name = name, destination = destination, collect = collectMedia, app = app
        let projectFile = session.fileURL
        phase = .working(progress: 0)
        task = Task { [weak self] in
            do {
                let result = try await ProHandoff.export(project, name: name, projectFile: projectFile, to: destination, collectMedia: collect,
                                                         overwrite: true) { self?.phase = .working(progress: $0) }
                let opened = app.map { ProHandoff.open(result.file, in: $0) } ?? .notAsked
                self?.report = result.report
                self?.phase = .done(file: result.file, opened: opened)
            } catch {
                self?.phase = Task.isCancelled ? .setup : .failed(error.localizedDescription)
            }
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .working = phase { phase = .setup }
    }
}

/// "Open in DaVinci Resolve / Final Cut Pro" and "Export Timeline": where
/// the FCPXML goes, whether to collect media beside it, what won't carry
/// over, then the handoff and the next step.
final class HandoffSheetController: NSWindowController {
    let model: HandoffModel
    var onClose: (() -> Void)?

    init(session: EditorSession, name: String, app: ProApp?, folder: URL?) {
        model = HandoffModel(session: session, name: name, app: app, folder: folder)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 320), styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
        super.init(window: panel)
        let view = HandoffView(model: model, chooseDestination: { [weak self] in self?.chooseDestination() },
                               close: { [weak self] in self?.dismiss() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.appearance = Theme.palette.appearance
        host.view.layoutSubtreeIfNeeded()
        let size = host.view.fittingSize
        panel.setContentSize(NSSize(width: 500, height: max(size.height, 280)))
    }
    required init?(coder: NSCoder) { fatalError() }

    func dismiss() {
        model.cancel()
        onClose?()
    }

    private func chooseDestination() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: FCPXMLWriter.fileExtension) ?? .xml]
        panel.nameFieldStringValue = model.destination.lastPathComponent
        panel.directoryURL = model.destination.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.model.destination = url
        }
    }
}

private struct HandoffView: View {
    @Bindable var model: HandoffModel
    let chooseDestination: () -> Void
    let close: () -> Void

    private var busy: Bool { if case .working = model.phase { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.title).font(.system(size: 15, weight: .semibold))
            Text(model.plan).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                Picker("Send to", selection: $model.app) {
                    Text("DaVinci Resolve").tag(ProApp?.some(.resolve))
                    Text("Final Cut Pro").tag(ProApp?.some(.finalCutPro))
                    Text("File only").tag(ProApp?.none)
                }
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(model.destination.path(percentEncoded: false))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 260, alignment: .leading)
                        Button("Choose…", action: chooseDestination)
                    }
                }
                Toggle(isOn: $model.collectMedia) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Collect media")
                        Text("Copy every file into “\(ProHandoff.mediaFolder(for: model.destination).lastPathComponent)” beside the timeline, so the folder travels whole. Off: the timeline points at the files where they are.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.columns)
            .disabled(busy)
            if model.replacesFile, case .setup = model.phase {
                Text("Replaces the existing \(model.destination.lastPathComponent).").font(.system(size: 11)).foregroundStyle(.orange)
            }
            reportList
            status
            HStack {
                Spacer()
                switch model.phase {
                case .working:
                    Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                case .done(let file, _):
                    Button("Reveal in Finder") { ProHandoff.reveal([file]) }
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                default:
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button(model.actionTitle) { model.start() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    /// What the file changes or leaves out, so nothing goes missing silently.
    @ViewBuilder private var reportList: some View {
        let items = model.report.items
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("What carries over").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            Label {
                                Text(item.message).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: icon(item.kind)).foregroundStyle(color(item.kind)).font(.system(size: 10.5))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
            }
        }
    }

    private func icon(_ kind: InterchangeReport.Kind) -> String {
        switch kind {
        case .dropped: "minus.circle"
        case .approximated: "arrow.triangle.swap"
        case .note: "info.circle"
        }
    }

    private func color(_ kind: InterchangeReport.Kind) -> Color {
        switch kind {
        case .dropped: .orange
        case .approximated: .secondary
        case .note: .secondary
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .setup:
            EmptyView()
        case .working(let progress):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: progress)
                Text(model.collectMedia ? "Collecting media… \(Int(progress * 100))%" : "Writing the timeline…")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        case .done(let file, let opened):
            VStack(alignment: .leading, spacing: 4) {
                Label("Saved \(file.lastPathComponent). \(opened.summary)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.system(size: 12))
                if case .launchedApp(let app) = opened {
                    Text(app.nextStep(file: file.lastPathComponent)).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .failed(let message):
            Label("Couldn't hand off: \(message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.system(size: 12))
        }
    }
}
