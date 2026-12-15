import Foundation

/// `editor_handoff`: the agent's way to the "Open in Resolve / Final Cut
/// Pro" actions (see `ProHandoff`), with the same report the sheet shows.
extension EditorAgentTools {
    /// The report as the agent reads it: what was left out, what was written
    /// another way, and notes.
    static func reportJSON(_ report: InterchangeReport) -> OrderedJSON {
        .obj([
            ("dropped", .strings(report.items(.dropped).map(\.message))),
            ("approximated", .strings(report.items(.approximated).map(\.message))),
            ("notes", .strings(report.items(.note).map(\.message))),
        ])
    }

    @MainActor
    static func handoff(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) async throws -> EditorToolResult {
        let action = input["action"] as? String ?? "export"
        let name = session.fileURL?.deletingPathExtension().lastPathComponent ?? "Untitled Project"
        let summary = label(tool: "editor_handoff", input: input) ?? "Handoff"
        switch action {
        case "preview":
            let report = ProHandoff.preview(session.project, name: name)
            return .json(.obj([
                ("format", .string("FCPXML \(FCPXMLWriter.version)")),
                ("report", reportJSON(report)),
            ]), summary: summary)
        case "reveal":
            let clips = try strings(input["clips"], key: "clips").map(Set.init) ?? session.selection.clips
            if let unknown = clips.first(where: { session.project.clip($0) == nil }) { throw EditError("no clip with id \(unknown)") }
            let files = ProHandoff.mediaFiles(in: session.project, clips: clips)
            guard !files.isEmpty else { throw EditError("those clips' media files aren't on disk (or the timeline is empty)") }
            ProHandoff.reveal(files)
            return .json(.obj([("revealed", .strings(files.map { target.display($0.path) }))]), summary: summary)
        case "export":
            var app: ProApp?
            if let appName = input["app"] as? String, appName != "none" {
                guard let named = ProApp(name: appName) else { throw EditError("app must be resolve, finalCutPro or none") }
                app = named
            }
            let file: URL
            if let path = input["path"] as? String, !path.isEmpty {
                var url = target.url(for: path)
                if url.pathExtension.isEmpty { url.appendPathExtension(FCPXMLWriter.fileExtension) }
                guard url.pathExtension.lowercased() == FCPXMLWriter.fileExtension else { throw EditError("the path must end .fcpxml") }
                file = url
            } else {
                file = ProHandoff.defaultDestination(name: name, projectFile: session.fileURL, folder: target.folder)
            }
            let result: ProHandoff.Result
            do {
                result = try await ProHandoff.export(session.project, name: name, projectFile: session.fileURL, to: file,
                                                     collectMedia: input["collectMedia"] as? Bool == true,
                                                     overwrite: input["overwrite"] as? Bool == true)
            } catch let failure as ProHandoff.Failure {
                let hint = failure.message.hasSuffix("already exists.") ? " Pass overwrite: true to replace it." : ""
                throw EditError(failure.message + hint)
            }
            var opened = ProHandoff.Opened.notAsked
            if let app, input["open"] as? Bool != false { opened = ProHandoff.open(result.file, in: app) }
            var nextStep: String?
            switch opened {
            case .launchedApp(let app), .openedFile(let app): nextStep = app.nextStep(file: result.file.lastPathComponent)
            case .notInstalled(let app): nextStep = "\(app.displayName) isn't installed on this Mac; the file is ready for another machine."
            case .notAsked: nextStep = app.map { $0.nextStep(file: result.file.lastPathComponent) }
            }
            return .json(.obj([
                ("file", .string(target.display(result.file.path))),
                ("format", .string("FCPXML \(FCPXMLWriter.version)")),
                ("app", app.map { .string($0.displayName) }),
                ("handedOff", .string(opened.summary)),
                ("nextStep", nextStep.map(OrderedJSON.string)),
                ("mediaFolder", result.mediaFolder.map { .string(target.display($0.path)) }),
                ("copied", result.mediaFolder == nil ? nil : .int(result.copied)),
                ("report", reportJSON(result.report)),
            ]), summary: summary)
        default:
            throw EditError("action must be export, preview or reveal")
        }
    }
}
