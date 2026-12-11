import Foundation
import CryptoKit

/// Blender files, previewed through Blender itself: when it's installed,
/// `blender --background` exports the file to USDZ (Y-up) in a cache keyed
/// by the file's identity and modification date, and the viewer shows that.
/// Conversions run in a child process, never on the main thread, with a
/// timeout, and are cancelled when nothing is waiting for them.
enum BlenderConverter {
    /// Where Blender may be. Tests replace this to simulate its absence.
    nonisolated(unsafe) static var candidates: [String] = {
        var paths = ["/Applications/Blender.app/Contents/MacOS/Blender",
                     NSHomeDirectory() + "/Applications/Blender.app/Contents/MacOS/Blender",
                     "/opt/homebrew/bin/blender", "/usr/local/bin/blender"]
        // `which blender`: the PATH a shell would search.
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            paths.append(String(directory) + "/blender")
        }
        return paths
    }()

    static let timeout: TimeInterval = 180

    static var executable: URL? {
        candidates.lazy.map { URL(fileURLWithPath: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Test runs convert into a temporary folder of their own.
    static var cacheDirectory: URL {
        if AppState.isTesting {
            return FileManager.default.temporaryDirectory.appendingPathComponent("CatalogTests-Blender", isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.grant.catalog/Blender-v1", isDirectory: true)
    }

    /// The converted file for `url`'s current version: its path, inode,
    /// size and modification date, so an edit converts again.
    static func cachedURL(for url: URL, in directory: URL = cacheDirectory) -> URL? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let identity = "\(url.standardizedFileURL.path)|\(inode)|\(size)|\(modified)"
        let key = SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key + ".usdz")
    }

    enum Failure: Error, Equatable {
        case notInstalled
        case timedOut
        case failed(String)

        var message: String {
            switch self {
            case .notInstalled: "Previewing Blender files needs Blender. Install it from blender.org, or open the file in its default app."
            case .timedOut: "Blender took too long to convert this file."
            case .failed(let detail): "Blender couldn’t convert this file." + (detail.isEmpty ? "" : "\n\(detail)")
            }
        }
    }

    /// A running conversion; cancelling ends Blender and drops the result.
    final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        let started = Date()

        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        fileprivate func attach(_ process: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            self.process = process
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let process = self.process
            lock.unlock()
            BlenderConverter.stop(process)
        }
    }

    fileprivate static func stop(_ process: Process?) {
        guard let process, process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// The exporter, run inside Blender: Y-up USDZ (which packs its
    /// textures). Options are passed only when this Blender has them;
    /// older ones without the orientation options export Z-up, and say so.
    static let script = """
    import bpy, sys
    out = sys.argv[sys.argv.index("--") + 1]
    known = bpy.ops.wm.usd_export.get_rna_type().properties.keys()
    wanted = dict(export_animation=True, convert_orientation=True,
                  export_global_forward_selection='NEGATIVE_Z', export_global_up_selection='Y')
    bpy.ops.wm.usd_export(filepath=out, **{k: v for k, v in wanted.items() if k in known})
    if 'convert_orientation' not in known:
        print("CATALOG_Z_UP")
    """

    /// Converts `url` (or finds it converted), calling back on the main
    /// queue with the USDZ and whether it's Z-up. Nil when it was cached
    /// and `completion` has already been called.
    @discardableResult
    static func convert(_ url: URL, cacheDirectory: URL = cacheDirectory, timeout: TimeInterval = timeout,
                        completion: @escaping (Result<(url: URL, zUp: Bool), Failure>) -> Void) -> Job? {
        guard let target = cachedURL(for: url, in: cacheDirectory) else {
            completion(.failure(.failed("The file can’t be read.")))
            return nil
        }
        let zUpMarker = target.appendingPathExtension("zup")
        if FileManager.default.fileExists(atPath: target.path) {
            completion(.success((target, FileManager.default.fileExists(atPath: zUpMarker.path))))
            return nil
        }
        guard let blender = executable else {
            completion(.failure(.notInstalled))
            return nil
        }
        let job = Job()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = run(blender: blender, source: url, target: target, zUpMarker: zUpMarker, timeout: timeout, job: job)
            DispatchQueue.main.async {
                guard !job.isCancelled else { return }
                completion(result)
            }
        }
        return job
    }

    private static func run(blender: URL, source: URL, target: URL, zUpMarker: URL, timeout: TimeInterval,
                            job: Job) -> Result<(url: URL, zUp: Bool), Failure> {
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Blender writes beside the target, then it's moved into place, so
        // a cancelled or failed run never leaves a half-written cache entry.
        let scratch = target.deletingLastPathComponent().appendingPathComponent("tmp-\(UUID().uuidString).usdz")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let process = Process()
        process.executableURL = blender
        // No startup file, add-ons or scripts the .blend carries.
        process.arguments = ["--background", "--factory-startup", "--disable-autoexec", source.path,
                             "--python-expr", script, "--", scratch.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        var log = Data()
        let logLock = NSLock()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            logLock.lock(); log.append(chunk); if log.count > 64_000 { log.removeFirst(log.count - 64_000) }; logLock.unlock()
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        guard job.attach(process) else { return .failure(.failed("Cancelled.")) }
        do { try process.run() } catch {
            return .failure(.failed(error.localizedDescription))
        }
        if job.isCancelled { stop(process) }
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            stop(process)
            _ = finished.wait(timeout: .now() + 3)
        }
        output.fileHandleForReading.readabilityHandler = nil
        logLock.lock(); let text = String(decoding: log, as: UTF8.self); logLock.unlock()
        if timedOut { return .failure(.timedOut) }
        guard !job.isCancelled else { return .failure(.failed("Cancelled.")) }
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: scratch.path) else {
            let lines = text.split(separator: "\n").map(String.init)
            let detail = lines.last { $0.contains("Error") || $0.contains("error") } ?? lines.last ?? ""
            return .failure(.failed(String(detail.prefix(300))))
        }
        let zUp = text.contains("CATALOG_Z_UP")
        try? FileManager.default.removeItem(at: target)
        do { try FileManager.default.moveItem(at: scratch, to: target) } catch {
            return .failure(.failed(error.localizedDescription))
        }
        if zUp { FileManager.default.createFile(atPath: zUpMarker.path, contents: Data()) }
        return .success((target, zUp))
    }
}
