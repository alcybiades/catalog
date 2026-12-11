import AVFoundation
import Foundation

// The editor's playback budgets (docs/video-editor.md), measured in the real
// app: generates a fixture project, launches dist/Catalog.app's executable
// in test mode (a temporary HOME, never the user's session) once per
// scenario with `CATALOG_EDITOR_LOG`, and reads the logs back.
//
//   benchmark-editor [--app path] [--keep]      run every scenario
//   benchmark-editor --fixtures <folder>        only write the fixture project
precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING before running the editor benchmark")
setbuf(stdout, nil)

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

/// Fixed ids, so scripted edits can name clips.
enum IDs {
    static let a = "media-a", b = "media-b", uhd = "media-uhd"
    static let v1a = "clip-v1-a", v1b = "clip-v1-b", v1uhd = "clip-v1-uhd", v2 = "clip-v2-overlay"
    static let a1a = "clip-a1-a", a1b = "clip-a1-b", a1uhd = "clip-a1-uhd"
    static let dissolve = "transition-v1", crossfade = "transition-a1"
}

/// 1080p30 H.264 ×2 (20 s, 1 s GOP, sound) and 4K30 HEVC (10 s, 2 s GOP).
/// V1: A [0,300) dissolving into B [300,600), then the 4K clip [600,900);
/// V2: B again, small, over frames 60–540 (two layers through the dissolve);
/// A1: their linked sound, crossfaded at the dissolve.
func writeFixtures(in folder: URL) async throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let a = Fixture(name: "a", url: folder.appendingPathComponent("a-1080p.mov"), color: RGB(r: 210, g: 60, b: 50), fps: .fps30, frames: 600,
                    size: PixelSize(width: 1920, height: 1080), codec: .h264, sound: .tone(440), rotated: false)
    let b = Fixture(name: "b", url: folder.appendingPathComponent("b-1080p.mov"), color: RGB(r: 50, g: 170, b: 80), fps: .fps30, frames: 600,
                    size: PixelSize(width: 1920, height: 1080), codec: .h264, sound: .tone(660), rotated: false)
    let uhd = Fixture(name: "uhd", url: folder.appendingPathComponent("uhd-hevc.mp4"), color: RGB(r: 50, g: 90, b: 210), fps: .fps30, frames: 300,
                      size: PixelSize(width: 3840, height: 2160), codec: .hevc, sound: .clicks, rotated: false)
    for (fixture, gop, rate) in [(a, 30, 20_000_000), (b, 30, 20_000_000), (uhd, 60, 50_000_000)] where !FileManager.default.fileExists(atPath: fixture.url.path) {
        let started = Date()
        try await FixtureMedia.writeMovie(fixture, keyFrameInterval: gop, bitRate: rate)
        print(String(format: "  wrote %@ in %.1f s", fixture.url.lastPathComponent, Date().timeIntervalSince(started)))
    }
    var refs: [MediaRef] = []
    for (url, id) in [(a.url, IDs.a), (b.url, IDs.b), (uhd.url, IDs.uhd)] {
        var ref = try await MediaLibrary.probe(url)
        ref.id = id
        refs.append(ref)
    }
    var v1a = Clip(id: IDs.v1a, mediaID: IDs.a, start: 0, duration: 300, linkID: "link-a")
    v1a.fadeIn = 0
    let v1b = Clip(id: IDs.v1b, mediaID: IDs.b, start: 300, duration: 300, sourceIn: RationalTime(value: 2, timescale: 1), linkID: "link-b")
    let v1uhd = Clip(id: IDs.v1uhd, mediaID: IDs.uhd, start: 600, duration: 300, linkID: "link-uhd")
    var overlay = Clip(id: IDs.v2, mediaID: IDs.b, start: 60, duration: 480, sourceIn: RationalTime(value: 3, timescale: 1))
    overlay.scale = 0.35
    overlay.position = Offset(x: 0.28, y: -0.26)
    overlay.opacity = 0.9
    let a1a = Clip(id: IDs.a1a, mediaID: IDs.a, start: 0, duration: 300, linkID: "link-a")
    let a1b = Clip(id: IDs.a1b, mediaID: IDs.b, start: 300, duration: 300, sourceIn: RationalTime(value: 2, timescale: 1), linkID: "link-b")
    let a1uhd = Clip(id: IDs.a1uhd, mediaID: IDs.uhd, start: 600, duration: 300, linkID: "link-uhd")
    let project = Project(settings: Settings(width: 1920, height: 1080, fps: .fps30), media: refs,
                          videoTracks: [Track(id: "V1", name: "V1", clips: [v1a, v1b, v1uhd],
                                              transitions: [Transition(id: IDs.dissolve, duration: 30, leftClip: IDs.v1a, rightClip: IDs.v1b)]),
                                        Track(id: "V2", name: "V2", clips: [overlay])],
                          audioTracks: [Track(id: "A1", name: "A1", clips: [a1a, a1b, a1uhd],
                                              transitions: [Transition(id: IDs.crossfade, duration: 30, leftClip: IDs.a1a, rightClip: IDs.a1b)])])
    let url = folder.appendingPathComponent("Benchmark.cve")
    try ProjectFile.write(project, to: url)
    return url
}

// MARK: Running the app

struct Run {
    let lines: [(time: Double, kind: String, fields: [String: String])]

    init(log: URL) {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        lines = text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let time = Double(parts[0]) else { return nil }
            var fields: [String: String] = [:]
            for part in parts.dropFirst(2) {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
            }
            return (time, String(parts[1]), fields)
        }
    }

    func values(_ kind: String, _ field: String, where filter: ([String: String]) -> Bool = { _ in true }) -> [Double] {
        lines.filter { $0.kind == kind && filter($0.fields) }.compactMap { $0.fields[field].flatMap(Double.init) }
    }

    func time(of kind: String, step: String? = nil) -> Double? {
        lines.first { $0.kind == kind && (step == nil || $0.fields["step"] == step) }?.time
    }
}

let appPath = argument(after: "--app") ?? "dist/Catalog.app/Contents/MacOS/Catalog"
let home = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-editor-benchmark-\(UUID().uuidString)", isDirectory: true)

func launch(_ name: String, project: URL, _ steps: [String], quitAfter: Double) -> Run {
    let log = home.appendingPathComponent("\(name).log")
    // A copy per run: edits autosave into the project.
    let copy = project.deletingLastPathComponent().appendingPathComponent("\(name).cve")
    try? FileManager.default.removeItem(at: copy)
    try? FileManager.default.copyItem(at: project, to: copy)
    let project = copy
    let process = Process()
    process.executableURL = URL(fileURLWithPath: appPath)
    process.arguments = ["--video-editor", project.path, "--theme", "dark"] + steps + ["--editor-quit-after", String(quitAfter)]
    var environment = ProcessInfo.processInfo.environment
    environment["CATALOG_TEST_MODE"] = "1"
    environment["HOME"] = home.path
    environment["CATALOG_EDITOR_LOG"] = log.path
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch {
        print("can't launch \(appPath): \(error.localizedDescription) (run `make app` first)")
        exit(1)
    }
    let deadline = Date().addingTimeInterval(quitAfter + 30)
    while process.isRunning && Date() < deadline { usleep(100_000) }
    if process.isRunning { process.terminate(); usleep(500_000); if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    return Run(log: log)
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

func verdict(_ ok: Bool) -> String { ok ? "met" : "MISSED" }

// MARK: Main

if let folder = argument(after: "--fixtures") {
    let url = try await writeFixtures(in: URL(fileURLWithPath: folder))
    print(url.path)
    exit(0)
}

try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
print("fixtures:")
let project = try await writeFixtures(in: home.appendingPathComponent("Fixtures", isDirectory: true))

// Warm the media caches (scrub audio, thumbnails) once, as an open project would have.
print("warm-up launch (media caches)…")
_ = launch("warmup", project: project, ["--editor-wait", "6"], quitAfter: 14)

print("playback…")
let playback = launch("playback", project: project, ["--editor-seek", "0", "--editor-play", "--editor-wait", "31"], quitAfter: 40)
let playStart = playback.time(of: "script", step: "--editor-play") ?? 0
let frameTimes = playback.lines.filter { $0.kind == "frame" }.compactMap { line -> (Double, Double)? in
    guard let t = line.fields["t"].flatMap(Double.init), let host = line.fields["host"].flatMap(Double.init) else { return nil }
    return (t, host)
}
func drops(in range: Range<Double>) -> (frames: Int, dropped: Int) {
    let shown = frameTimes.filter { range.contains($0.0) }
    let dropped = playback.lines.filter { $0.kind == "drop" }.filter { range.contains(Double($0.fields["at"] ?? "") ?? -1) }
        .compactMap { Int($0.fields["n"] ?? "") }.reduce(0, +)
    return (shown.count, dropped)
}
let layered = drops(in: 0.1..<19.9)
let uhdPlay = drops(in: 20.1..<29.9)
let stalls = playback.values("main", "stall")
print(String(format: "  1080p30 H.264, two layers + dissolve: %d frames shown, %d dropped  (budget: none dropped: %@)",
             layered.frames, layered.dropped, verdict(layered.dropped == 0 && layered.frames > 500)))
print(String(format: "  4K30 HEVC (long GOP): %d frames shown, %d dropped", uhdPlay.frames, uhdPlay.dropped))
print(String(format: "  main thread over 8 ms while playing: %d times (worst %.1f ms)", stalls.count, stalls.max() ?? 0))
_ = playStart

print("scrubbing…")
let scrub = launch("scrub", project: project, [
    "--editor-scrub", "0,590,3", "--editor-scrub", "590,10,3", "--editor-scrub", "100,160,4", "--editor-wait", "1",
    "--editor-scrub", "600,890,3", "--editor-scrub", "890,610,3", "--editor-scrub", "700,740,4",
], quitAfter: 32)
let scrubLines = scrub.lines.filter { $0.kind == "scrub" }
let hd = scrubLines.filter { (Int($0.fields["frame"] ?? "") ?? 0) < 600 }.compactMap { Double($0.fields["latency"] ?? "") }
let uhd = scrubLines.filter { (Int($0.fields["frame"] ?? "") ?? 0) >= 600 }.compactMap { Double($0.fields["latency"] ?? "") }
let scrubAudio = scrub.values("scrubaudio", "latency")
let scrubStalls = scrub.values("main", "stall")
print(String(format: "  1080p H.264 pointer → frame: p50 %.1f ms, p95 %.1f ms over %d steps  (budget p50 < 25, p95 < 60: %@)",
             percentile(hd, 0.5), percentile(hd, 0.95), hd.count, verdict(percentile(hd, 0.5) < 25 && percentile(hd, 0.95) < 60)))
print(String(format: "  4K HEVC long-GOP pointer → frame: p50 %.1f ms, p95 %.1f ms over %d steps", percentile(uhd, 0.5), percentile(uhd, 0.95), uhd.count))
print(String(format: "  scrub audio, position → sound: p50 %.1f ms, p95 %.1f ms over %d grains  (budget < 30: %@)",
             percentile(scrubAudio, 0.5), percentile(scrubAudio, 0.95), scrubAudio.count, verdict(percentile(scrubAudio, 0.95) < 30)))
print(String(format: "  main thread over 8 ms while scrubbing: %d times (worst %.1f ms)", scrubStalls.count, scrubStalls.max() ?? 0))

print("edits…")
func setOpacity(_ value: Double) -> String { #"{"op":"setClip","id":"\#(IDs.v2)","opacity":\#(value)}"# }
func move(_ delta: Int) -> String { #"{"op":"moveClips","ids":["\#(IDs.v2)"],"deltaFrames":\#(delta)}"# }
var editSteps = ["--editor-seek", "200"]
for index in 0..<6 { editSteps += ["--editor-apply", setOpacity(index % 2 == 0 ? 0.5 : 0.9)] }
for index in 0..<6 { editSteps += ["--editor-apply", move(index % 2 == 0 ? 10 : -10)] }
editSteps += ["--editor-seek", "100", "--editor-play", "--editor-wait", "1.5"]
for index in 0..<3 { editSteps += ["--editor-apply", move(index % 2 == 0 ? 10 : -10), "--editor-wait", "1"] }
editSteps += ["--editor-pause"]
let edits = launch("edits", project: project, editSteps, quitAfter: 24)
let fast = edits.values("swap", "latency") { $0["kind"] == "fast" }
let item = edits.values("swap", "latency") { $0["kind"] == "item" }
let playing = edits.values("swap", "latency") { $0["kind"] == "playing" }
let builds = edits.values("build", "ms")
let editDrops = edits.lines.filter { $0.kind == "drop" }.compactMap { Int($0.fields["n"] ?? "") }.reduce(0, +)
print(String(format: "  in place (opacity), paused: p50 %.1f ms, max %.1f ms over %d edits  (budget < 50: %@)",
             percentile(fast, 0.5), fast.max() ?? .nan, fast.count, verdict((fast.max() ?? 1e9) < 50)))
print(String(format: "  new item (move a clip), paused: p50 %.1f ms, max %.1f ms over %d edits  (budget < 50: %@)",
             percentile(item, 0.5), item.max() ?? .nan, item.count, verdict(percentile(item, 0.5) < 50)))
print(String(format: "  new item while playing (prerolled, switched on a shared host time): p50 %.1f ms, max %.1f ms over %d edits; frames dropped: %d",
             percentile(playing, 0.5), playing.max() ?? .nan, playing.count, editDrops))
print(String(format: "  composition builds: median %.2f ms", percentile(builds, 0.5)))

if !arguments.contains("--keep") { try? FileManager.default.removeItem(at: home) } else { print("kept \(home.path)") }
try? FileManager.default.removeItem(at: AppState.supportDirectory)
