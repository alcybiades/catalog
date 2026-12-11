import Foundation

/// The test executable's pass/fail bookkeeping, as the other suites print it.
@MainActor enum Harness {
    static var failures = 0
}

@MainActor
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition {
        print("PASS \(name)")
    } else {
        Harness.failures += 1
        let detail = detail()
        print("FAIL \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

/// Runs `body`, expecting an `EditError` whose message contains `fragment`.
@MainActor
func expectEditError(_ name: String, containing fragment: String, _ body: () throws -> Void) {
    do {
        try body()
        check(name, false, "no error thrown")
    } catch let error as EditError {
        check(name, error.message.contains(fragment), error.message)
    } catch {
        check(name, false, "unexpected \(error)")
    }
}

/// Polls until `condition` holds (letting the main queue run), or times out.
@MainActor
@discardableResult
func waitUntil(_ name: String, timeout: Double = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    if !condition() { check("\(name) before timeout", false) }
    return condition()
}

/// A track's clips as "[start,end)" ranges, for compact assertions.
func layout(_ project: Project, _ trackID: String) -> String {
    (project.track(trackID)?.clips ?? []).map { "[\($0.start),\($0.end))" }.joined(separator: " ")
}

/// A project with tracks V1, V2, A1, A2 (ids equal to names) at 30 fps.
func testProject(media: [MediaRef] = []) -> Project {
    Project(settings: Settings(width: 1920, height: 1080, fps: .fps30), media: media,
            videoTracks: [Track(id: "V1", name: "V1"), Track(id: "V2", name: "V2")],
            audioTracks: [Track(id: "A1", name: "A1"), Track(id: "A2", name: "A2")])
}

/// Stand-in pool items for reducer tests (they never touch the files).
let tenSeconds = MediaRef(id: "m10", path: "/fixtures/ten.mov", kind: .video, duration: 10, size: PixelSize(width: 1920, height: 1080), fps: 30)
let silentVideo = MediaRef(id: "silent", path: "/fixtures/silent.mov", kind: .video, duration: 10, size: PixelSize(width: 1920, height: 1080), fps: 30, hasVideo: true, hasAudio: false)
let stillRef = MediaRef(id: "still", path: "/fixtures/still.png", kind: .image, size: PixelSize(width: 800, height: 600))
let soundRef = MediaRef(id: "sound", path: "/fixtures/sound.wav", kind: .audio, duration: 10)
