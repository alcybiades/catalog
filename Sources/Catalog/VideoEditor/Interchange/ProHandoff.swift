import AppKit
import AVFoundation

/// The finishing apps a project can be handed to.
enum ProApp: String, CaseIterable, Sendable {
    case resolve, finalCutPro

    var displayName: String {
        switch self {
        case .resolve: "DaVinci Resolve"
        case .finalCutPro: "Final Cut Pro"
        }
    }

    /// Bundle ids, preferred first (Resolve Studio and the free version
    /// share the first; Final Cut Pro's trial has its own).
    var bundleIDs: [String] {
        switch self {
        case .resolve: ["com.blackmagic-design.DaVinciResolve", "com.blackmagic-design.DaVinciResolveLite"]
        case .finalCutPro: ["com.apple.FinalCut", "com.apple.FinalCutTrial"]
        }
    }

    /// Final Cut Pro imports an `.fcpxml` it's asked to open. Resolve
    /// registers no timeline file types with Launch Services, and its
    /// scripting API (which can import one) needs Resolve Studio, Resolve
    /// already running with a project open and external scripting turned
    /// on in its preferences, so Catalog opens Resolve and shows the file.
    var opensFilesDirectly: Bool { self == .finalCutPro }

    /// What the person does next, once the file is written.
    func nextStep(file: String) -> String {
        switch self {
        case .resolve: "In DaVinci Resolve, open (or create) a project, then choose File ▸ Import ▸ Timeline… and pick “\(file)”."
        case .finalCutPro: "Final Cut Pro imports “\(file)” and asks which library to put it in."
        }
    }

    /// Where the app is installed, if it is.
    @MainActor var location: URL? { bundleIDs.lazy.compactMap { ProHandoff.locate($0) }.first }

    /// `resolve`, `fcp`, `finalCutPro`… as typed by an agent or a flag.
    init?(name: String) {
        switch name.lowercased().replacingOccurrences(of: " ", with: "") {
        case "resolve", "davinci", "davinciresolve": self = .resolve
        case "fcp", "fcpx", "finalcut", "finalcutpro": self = .finalCutPro
        default: return nil
        }
    }
}

/// Hands a project to a finishing app: writes it as FCPXML (with the
/// media optionally collected beside it), then opens it in the app, or
/// opens the app and shows the file where the app can't take it directly.
@MainActor enum ProHandoff {
    /// Test-mode flags (see `configureForTesting`).
    static let valueFlags: Set<String> = ["--handoff-apps", "--editor-handoff-sheet"]

    /// Finds an installed app by bundle id (test mode substitutes its own).
    static var locate: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }

    struct Result: Sendable {
        var file: URL
        /// The folder media was collected into, if it was.
        var mediaFolder: URL?
        var copied = 0
        var report: InterchangeReport
    }

    /// What happened when the file was handed over.
    enum Opened: Equatable {
        case notAsked
        /// The app was asked to open the file.
        case openedFile(ProApp)
        /// The app was opened and the file shown in Finder, for the person to import.
        case launchedApp(ProApp)
        /// The app isn't installed; the file was shown in Finder.
        case notInstalled(ProApp)

        var summary: String {
            switch self {
            case .notAsked: "Saved the timeline."
            case .openedFile(let app): "Sent the timeline to \(app.displayName)."
            case .launchedApp(let app): "Opened \(app.displayName) and showed the timeline file in Finder."
            case .notInstalled(let app): "\(app.displayName) isn't installed here; showed the timeline file in Finder."
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// `<Project>.fcpxml` beside the project file (else in `folder`, else Movies).
    static func defaultDestination(name: String, projectFile: URL?, folder: URL?) -> URL {
        let directory = projectFile?.deletingLastPathComponent() ?? folder
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
        let stem = projectFile?.deletingPathExtension().lastPathComponent ?? name
        return directory.appendingPathComponent(stem).appendingPathExtension(FCPXMLWriter.fileExtension)
    }

    /// The folder media is collected into: `<file name> Media` beside it.
    static func mediaFolder(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(file.deletingPathExtension().lastPathComponent + " Media", isDirectory: true)
    }

    /// What the export would say, without probing files or writing anything
    /// (for the sheet, as settings change).
    static func preview(_ project: Project, name: String) -> InterchangeReport {
        FCPXMLWriter.write(project, options: FCPXMLWriter.Options(projectName: name)).report
    }

    /// Writes `project` as FCPXML to `file`. With `collectMedia`, first copies
    /// every pool file into `mediaFolder(for: file)` and points the timeline
    /// at the copies. Refuses to write over the project or its media, and
    /// over an existing file unless `overwrite`.
    static func export(_ project: Project, name: String, projectFile: URL?, to file: URL, collectMedia: Bool, overwrite: Bool,
                       progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> Result {
        guard project.duration > 0 else { throw Failure(message: "The timeline is empty; there's nothing to hand off.") }
        let destination = file.standardizedFileURL
        let protected = Set(project.media.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path } + [projectFile?.standardizedFileURL.path].compactMap { $0 })
        guard !protected.contains(destination.path) else {
            throw Failure(message: "\(destination.lastPathComponent) is the project or one of its media files; choose another name.")
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else {
            throw Failure(message: "The folder \(destination.deletingLastPathComponent().path) doesn't exist.")
        }
        if FileManager.default.fileExists(atPath: destination.path), !overwrite {
            throw Failure(message: "\(destination.path) already exists.")
        }

        var extra = InterchangeReport()
        var options = FCPXMLWriter.Options(projectName: name)
        options.assets = await assetInfo(for: project.media)
        let missing = project.media.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if !missing.isEmpty {
            extra.add(.dropped, "\(countNoun(missing.count, "media file")) missing on disk (\(missing.prefix(3).map(\.name).joined(separator: ", "))\(missing.count > 3 ? "…" : "")): they'll import offline.")
        }

        var folder: URL?
        var copied = 0
        if collectMedia {
            let target = mediaFolder(for: destination)
            let present = project.media.filter { FileManager.default.fileExists(atPath: $0.path) }
            let (urls, count) = try await copyMedia(present, into: target, progress: progress)
            options.mediaURLs = urls
            folder = target
            copied = count
            extra.add(.note, "Media collected into “\(target.lastPathComponent)” beside the timeline (\(countNoun(count, "file")) copied, \(present.count - count) already there).")
        }

        let output = FCPXMLWriter.write(project, options: options)
        let xml = output.xml
        try await Task.detached { try Data(xml.utf8).write(to: destination, options: .atomic) }.value
        var report = extra
        for item in output.report.items { report.add(item.kind, item.message) }
        EditorLog.shared.log("handoff", "wrote \(destination.lastPathComponent) collect=\(collectMedia) items=\(report.items.count)")
        return Result(file: destination, mediaFolder: folder, copied: copied, report: report)
    }

    /// Hands the written file to `app`, or shows it in Finder when the app
    /// can't take it (or isn't installed). Test mode only logs.
    static func open(_ file: URL, in app: ProApp) -> Opened {
        guard let location = app.location else {
            reveal([file])
            return .notInstalled(app)
        }
        let outcome: Opened = app.opensFilesDirectly ? .openedFile(app) : .launchedApp(app)
        if AppState.isTesting {
            EditorLog.shared.log("handoff", "open app=\(app.rawValue) file=\(file.lastPathComponent) outcome=\(outcome)")
            return outcome
        }
        let configuration = NSWorkspace.OpenConfiguration()
        if app.opensFilesDirectly {
            NSWorkspace.shared.open([file], withApplicationAt: location, configuration: configuration)
        } else {
            NSWorkspace.shared.openApplication(at: location, configuration: configuration)
            reveal([file])
        }
        return outcome
    }

    /// Shows files in Finder (test mode only logs).
    static func reveal(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if AppState.isTesting {
            EditorLog.shared.log("handoff", "reveal \(urls.map(\.lastPathComponent).joined(separator: ","))")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// The media files behind `clipIDs` (every clip's, if none), existing
    /// files only, in pool order.
    static func mediaFiles(in project: Project, clips clipIDs: Set<String>) -> [URL] {
        let used: Set<String>
        if clipIDs.isEmpty {
            used = Set(project.trackAddresses.flatMap { project[track: $0].clips.map(\.mediaID) })
        } else {
            used = Set(clipIDs.compactMap { project.clip($0)?.mediaID })
        }
        return project.media.filter { used.contains($0.id) && FileManager.default.fileExists(atPath: $0.path) }.map(\.url)
    }

    // MARK: Probing

    /// Timecode start and audio format per media file, read off the main thread.
    static func assetInfo(for media: [MediaRef]) async -> [String: FCPXMLWriter.AssetInfo] {
        var info: [String: FCPXMLWriter.AssetInfo] = [:]
        for item in media where item.kind != .image && FileManager.default.fileExists(atPath: item.path) {
            let url = item.url
            var entry = FCPXMLWriter.AssetInfo()
            if item.kind == .video { entry.timecodeStart = await timecodeStart(of: url) }
            if item.hasAudio, let (channels, rate) = await EditorAgentTools.audioInfo(url) {
                entry.audioChannels = channels
                entry.audioRate = Int(rate.rounded())
            }
            info[item.id] = entry
        }
        return info
    }

    /// When a movie's timecode track starts (a camera file's 01:00:00:00),
    /// in seconds of real time; nil without one.
    nonisolated static func timecodeStart(of url: URL) async -> RationalTime? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        // The first buffers can be empty markers (an edit boundary); take the first with data.
        var found: (CMBlockBuffer, CMFormatDescription)?
        for _ in 0..<8 {
            guard let sample = output.copyNextSampleBuffer() else { break }
            if let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) {
                found = (block, format)
                break
            }
        }
        guard let (block, format) = found else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes) == noErr else { return nil }
        let frameNumber: Int64
        switch CMFormatDescriptionGetMediaSubType(format) {
        case kCMTimeCodeFormatType_TimeCode32 where length >= 4:
            frameNumber = Int64(Int32(bitPattern: bytes[0..<4].reduce(0) { $0 << 8 | UInt32($1) }))
        case kCMTimeCodeFormatType_TimeCode64 where length >= 8:
            frameNumber = Int64(bitPattern: bytes[0..<8].reduce(0) { $0 << 8 | UInt64($1) })
        default:
            return nil
        }
        let frameDuration = CMTimeCodeFormatDescriptionGetFrameDuration(format)
        guard frameNumber > 0, frameDuration.isNumeric, frameDuration.value > 0 else { return nil }
        return RationalTime(value: frameNumber * frameDuration.value, timescale: frameDuration.timescale)
    }

    // MARK: Collecting media

    /// Copies each file into `folder` (made if needed), keeping names and
    /// adding " 2", " 3"… where different files share one; a file already
    /// there with the same size is reused. Returns where each media now is.
    static func copyMedia(_ media: [MediaRef], into folder: URL,
                          progress: @escaping @MainActor (Double) -> Void) async throws -> ([String: URL], Int) {
        let jobs = media.map { (id: $0.id, source: $0.url) }
        return try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let sizes = jobs.map { (try? manager.attributesOfItem(atPath: $0.source.path)[.size] as? Int64) ?? 0 }
            let total = max(sizes.reduce(0, +), 1)
            var done: Int64 = 0
            var urls: [String: URL] = [:]
            var taken: Set<String> = []
            var copied = 0
            for (index, job) in jobs.enumerated() {
                try Task.checkCancellation()
                let source = job.source.standardizedFileURL
                if source.deletingLastPathComponent().path == folder.standardizedFileURL.path {
                    urls[job.id] = source
                    taken.insert(source.lastPathComponent.lowercased())
                    done += sizes[index]
                    continue
                }
                let stem = source.deletingPathExtension().lastPathComponent, ext = source.pathExtension
                var candidate = folder.appendingPathComponent(source.lastPathComponent)
                var counter = 2
                while true {
                    let name = candidate.lastPathComponent.lowercased()
                    let existingSize = try? manager.attributesOfItem(atPath: candidate.path)[.size] as? Int64
                    if !taken.contains(name), existingSize == nil { break }
                    if !taken.contains(name), existingSize == sizes[index] { break }
                    candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)")
                    counter += 1
                }
                taken.insert(candidate.lastPathComponent.lowercased())
                if !manager.fileExists(atPath: candidate.path) {
                    try manager.copyItem(at: source, to: candidate)
                    copied += 1
                }
                urls[job.id] = candidate
                done += sizes[index]
                let fraction = Double(done) / Double(total)
                await MainActor.run { progress(fraction) }
            }
            return (urls, copied)
        }.value
    }

    // MARK: Test mode

    /// `--handoff-apps resolve,fcp` (or `none`; test mode) says which apps
    /// are installed; handing off then only logs (`CATALOG_EDITOR_LOG`).
    /// Test runs never launch or reveal anything, flag or not.
    static func configureForTesting() {
        guard AppState.isTesting else { return }
        var installed: Set<ProApp> = []
        if let index = CommandLine.arguments.firstIndex(of: "--handoff-apps"), CommandLine.arguments.indices.contains(index + 1) {
            installed = Set(CommandLine.arguments[index + 1].split(separator: ",").compactMap { ProApp(name: String($0)) })
        }
        locate = { id in
            guard let app = ProApp.allCases.first(where: { $0.bundleIDs.contains(id) }), installed.contains(app) else { return nil }
            return URL(fileURLWithPath: "/Applications/\(app.displayName).app")
        }
    }
}
