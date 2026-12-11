import AVFoundation

// Measures the composition builder against its budget (300 clips < 30 ms)
// and how fast media caches fill, on generated fixtures. Read-only apart
// from a temporary folder it removes.
precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING before running the video benchmark")
setbuf(stdout, nil)

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-video-benchmark-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

// Ten seconds of 1080p30 H.264 with sound: the source for every clip.
let source = Fixture(name: "source", url: folder.appendingPathComponent("source.mov"), color: RGB(r: 200, g: 80, b: 40), fps: .fps30,
                     frames: 300, size: PixelSize(width: 1920, height: 1080), codec: .h264, sound: .tone(440), rotated: false)
var started = Date()
try await FixtureMedia.writeMovie(source)
print(String(format: "fixture: 10 s of 1080p30 H.264 written in %.1f s", Date().timeIntervalSince(started)))

var media = try await MediaLibrary.probe(source.url)
media.id = "source"
let library = MediaLibrary(cacheDirectory: folder.appendingPathComponent("Cache", isDirectory: true))
let loaded = try await library.load(media)

/// A timeline like a real cut: 1.5 s clips on V1 with linked audio on A1, a
/// dissolve (and audio crossfade) on most cuts, and some fades and transforms.
func timeline(clips count: Int) throws -> Project {
    var project = Project(settings: Settings(width: 1920, height: 1080, fps: .fps30), media: [media])
    let track = project.videoTracks[0].id
    let inserts = (0..<count).map { index in
        EditCommand.insertClip(mediaID: "source", track: track, at: index * 45, sourceIn: RationalTime(seconds: Double(index % 5)), duration: 45)
    }
    project = try project.applying(.batch(commands: inserts)).project
    let clips = project.videoTracks[0].clips
    var extra: [EditCommand] = []
    // Clips starting at second 0 of the source have no head handle to dissolve from.
    for index in 1..<clips.count where index % 5 != 0 && index % 3 != 0 {
        extra.append(.addTransition(track: track, leftClip: clips[index - 1].id, rightClip: clips[index].id, duration: 12))
    }
    for index in stride(from: 2, to: clips.count, by: 7) {
        extra.append(.setClip(id: clips[index].id, properties: ClipProperties(fadeOut: 5, opacity: 0.9, crop: Crop(left: 0.1), scale: 1.1)))
    }
    return try project.applying(.batch(commands: extra)).project
}

print("composition build (median of 15, after a warm-up):")
for count in [50, 300, 1000] {
    let project = try timeline(clips: count)
    _ = CompositionBuilder.build(project, media: ["source": loaded])
    var times: [Double] = []
    for _ in 0..<15 {
        let start = CFAbsoluteTimeGetCurrent()
        let built = CompositionBuilder.build(project, media: ["source": loaded])
        times.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        precondition(built.segments.count == count * 2)
    }
    times.sort()
    let budget = count == 300 ? (times[7] < 30 ? "  (budget 30 ms: met)" : "  (budget 30 ms: MISSED)") : ""
    print(String(format: "  %4d clips (+%d linked audio): median %.2f ms, max %.2f ms%@", count, count, times[7], times.last!, budget))
}

print("cache generation, 10 s of 1080p30:")
started = Date()
_ = try await library.scrubAudio(media)
let audioSeconds = Date().timeIntervalSince(started)
print(String(format: "  scrub audio + peaks: %.2f s (%.0f× real time)", audioSeconds, media.duration / audioSeconds))
started = Date()
var count = 0
for try await _ in library.prepare(media) { count += 1 }
let thumbnailSeconds = Date().timeIntervalSince(started)
let thumbnails = Int((media.duration / MediaLibrary.thumbnailInterval(for: media)).rounded(.up))
print(String(format: "  %d filmstrip thumbnails: %.2f s (%.0f per second)", thumbnails, thumbnailSeconds, Double(thumbnails) / thumbnailSeconds))
started = Date()
let reopened = MediaLibrary(cacheDirectory: folder.appendingPathComponent("Cache", isDirectory: true))
for index in 0..<thumbnails { _ = try await reopened.thumbnail(media, at: Double(index) * 0.5, height: 96) }
_ = try await reopened.peaks(media, range: 0..<10, buckets: 2000)
print(String(format: "  reopening every cache on a later launch: %.0f ms", Date().timeIntervalSince(started) * 1000))

try? FileManager.default.removeItem(at: folder)
try? FileManager.default.removeItem(at: AppState.supportDirectory)
