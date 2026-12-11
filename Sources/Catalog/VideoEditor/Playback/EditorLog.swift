import Foundation
import QuartzCore

/// Measurements from the editor's playback path, written to the file named
/// by `CATALOG_EDITOR_LOG` (nothing is recorded without it). One line per
/// event, `<seconds since launch> <kind> key=value…`, so a benchmark can
/// parse it:
///
/// - `frame t=<item seconds> host=<display time>`: a frame shown while playing;
///   `drop n=<count>`: frames the display skipped.
/// - `scrub request=<ms> shown=<ms> latency=<ms> frame=<n>`: one pointer step.
/// - `swap kind=fast|item latency=<ms>`: an edit until its frame showed.
/// - `scrubaudio latency=<ms>`: a scrub position until its grain sounded.
/// - `main stall=<ms>`: the main thread was busy longer than 8 ms while
///   playing or scrubbing.
///
/// Thread-safe; lines are buffered and flushed off the calling thread.
final class EditorLog: @unchecked Sendable {
    static let shared = EditorLog(path: ProcessInfo.processInfo.environment["CATALOG_EDITOR_LOG"])

    let isEnabled: Bool
    private let handle: FileHandle?
    private let lock = NSLock()
    private var buffer: [String] = []
    private let queue = DispatchQueue(label: "catalog.editor-log", qos: .utility)
    private var flushScheduled = false

    init(path: String?) {
        if let path, !path.isEmpty {
            FileManager.default.createFile(atPath: path, contents: nil)
            handle = FileHandle(forWritingAtPath: path)
        } else {
            handle = nil
        }
        isEnabled = handle != nil
    }

    /// Host time in seconds, the clock every line uses (CACurrentMediaTime).
    static var now: Double { CACurrentMediaTime() }

    func log(_ kind: String, _ fields: @autoclosure () -> String) {
        guard isEnabled else { return }
        let line = String(format: "%.4f ", Self.now) + kind + " " + fields() + "\n"
        lock.lock()
        buffer.append(line)
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        if schedule { queue.asyncAfter(deadline: .now() + 0.05) { self.flush() } }
    }

    func flush() {
        lock.lock()
        let lines = buffer
        buffer.removeAll()
        flushScheduled = false
        lock.unlock()
        guard let handle, !lines.isEmpty else { return }
        handle.seekToEndOfFile()
        handle.write(Data(lines.joined().utf8))
    }

    /// Flushes now, waiting for it (before quitting).
    func flushSynchronously() {
        queue.sync { self.flush() }
    }

    static func ms(_ seconds: Double) -> String { String(format: "%.2f", seconds * 1000) }
}

/// Watches the main thread while playback or scrubbing runs: a heartbeat
/// posted to the main queue every 4 ms from a background timer, and any
/// that arrives more than 8 ms late is logged as a stall.
final class MainThreadWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "catalog.editor-watchdog", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var pending: Double?
    private(set) var worst: Double = 0

    func start() {
        guard EditorLog.shared.isEnabled, timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(4))
        timer.setEventHandler { [weak self] in self?.beat() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func beat() {
        lock.lock()
        if let sent = pending {
            lock.unlock()
            // Still waiting: report how late it is once it lands.
            _ = sent
            return
        }
        let sent = EditorLog.now
        pending = sent
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let delay = EditorLog.now - sent
            self.lock.lock()
            self.pending = nil
            self.worst = max(self.worst, delay)
            self.lock.unlock()
            if delay > 0.008 { EditorLog.shared.log("main", "stall=\(EditorLog.ms(delay))") }
        }
    }
}
