import AVFoundation
import Foundation
import ImageIO

// End-to-end check of the editor's assistant tools over HTTP, with curl,
// against the real app: generates fixture movies (burned-in frame numbers)
// and an empty project in a temporary folder, launches dist/Catalog.app's
// executable in test mode (a temporary HOME, never the user's session) with
// `--video-editor <project> --editor-mcp-info <file>`, then drives the
// in-app MCP server: import, one editor_apply batch (insert, split, move,
// cross dissolve, crop, fades), editor_view frames read back, undo.
//
//   editor-mcp-test [--app path] [--keep] [--fixtures-only <folder>] [--snapshot <png>]
//
// With `--snapshot`, the window is captured after the batch (and an
// editor_playback reveal), and the timeline's log must show the batch
// arriving as an animated outside change.
precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING")
setbuf(stdout, nil)

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") } else {
        failures += 1
        print("FAIL \(name)" + (detail().isEmpty ? "" : " — \(detail().prefix(1500))"))
    }
}

/// a-1080p (red, 440 Hz) and b-1080p (green, 660 Hz): 5 s at 30 fps, and an empty project beside them.
func writeFixtures(in folder: URL) async throws -> (project: URL, a: Fixture, b: Fixture) {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let a = Fixture(name: "a", url: folder.appendingPathComponent("a-1080p.mov"), color: RGB(r: 210, g: 60, b: 50), fps: .fps30, frames: 150,
                    size: PixelSize(width: 1920, height: 1080), codec: .h264, sound: .tone(440), rotated: false)
    let b = Fixture(name: "b", url: folder.appendingPathComponent("b-1080p.mov"), color: RGB(r: 50, g: 170, b: 80), fps: .fps30, frames: 150,
                    size: PixelSize(width: 1920, height: 1080), codec: .h264, sound: .tone(660), rotated: false)
    for fixture in [a, b] where !FileManager.default.fileExists(atPath: fixture.url.path) {
        try await FixtureMedia.writeMovie(fixture, keyFrameInterval: 30, bitRate: 12_000_000)
    }
    let project = folder.appendingPathComponent("Agent Cut.cve")
    try ProjectFile.write(Project(settings: Settings(width: 1920, height: 1080, fps: .fps30)), to: project)
    return (project, a, b)
}

if let folder = argument(after: "--fixtures-only") {
    let written = try await writeFixtures(in: URL(fileURLWithPath: folder))
    print(written.project.path)
    exit(0)
}

let appPath = argument(after: "--app") ?? "dist/Catalog.app/Contents/MacOS/Catalog"
let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-editor-mcp-\(UUID().uuidString)", isDirectory: true)
let home = root.appendingPathComponent("home", isDirectory: true)
let media = root.appendingPathComponent("Project", isDirectory: true)
try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
let (projectURL, _, _) = try await writeFixtures(in: media)
let infoURL = root.appendingPathComponent("mcp.json")
let output = root.appendingPathComponent("frames", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

// MARK: Launch the test-mode app

let process = Process()
process.executableURL = URL(fileURLWithPath: appPath)
let snapshotPath = argument(after: "--snapshot")
let timelineLog = root.appendingPathComponent("timeline.log")
process.arguments = ["--video-editor", projectURL.path, "--editor-mcp-info", infoURL.path, "--editor-quit-after", "240"]
    + (snapshotPath.map { ["--snapshot", $0, "--snapshot-delay", "25", "--frame", "40,40,1440,900"] } ?? [])
    + (arguments.contains("--theme") ? ["--theme", argument(after: "--theme") ?? "dark"] : [])
var environment = ProcessInfo.processInfo.environment
environment["CATALOG_TIMELINE_LOG"] = timelineLog.path
environment["CATALOG_TEST_MODE"] = "1"
environment["HOME"] = home.path
environment["CATALOG_EDITOR_LOG"] = root.appendingPathComponent("editor.log").path
process.environment = environment
process.standardOutput = FileHandle.nullDevice
process.standardError = FileHandle.nullDevice
do { try process.run() } catch {
    print("can't launch \(appPath): \(error.localizedDescription) (run `make app` first)")
    exit(1)
}
func finish() -> Never {
    if process.isRunning { process.terminate(); usleep(500_000) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    if arguments.contains("--keep") { print("kept \(root.path)") } else { try? FileManager.default.removeItem(at: root) }
    print(failures == 0 ? "All editor MCP checks passed" : "\(failures) editor MCP check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

let deadline = Date().addingTimeInterval(60)
while !FileManager.default.fileExists(atPath: infoURL.path), process.isRunning, Date() < deadline { usleep(200_000) }
guard let infoData = try? Data(contentsOf: infoURL), let info = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
      let url = info["url"] as? String, let token = info["token"] as? String else {
    check("the app wrote its MCP endpoint", false)
    finish()
}
check("the app wrote its MCP endpoint", url.hasPrefix("http://127.0.0.1:"), url)

// MARK: curl

/// The token goes in a header file, never curl's command line.
let headerFile = root.appendingPathComponent("headers.txt")
try "Authorization: Bearer \(token)\nContent-Type: application/json\nAccept: application/json, text/event-stream\n".write(to: headerFile, atomically: true, encoding: .utf8)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: headerFile.path)

/// Runs curl, returning (HTTP status, body).
func curl(_ body: String?, headers: [String] = ["@" + headerFile.path], method: String = "POST", to target: String = url) -> (Int, Data) {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var args = ["-s", "-X", method, "-w", "\n%{http_code}", "--max-time", "120"]
    for header in headers { args += ["-H", header] }
    if body != nil { args += ["--data-binary", "@-"] }
    curl.arguments = args + [target]
    let input = Pipe(), out = Pipe()
    curl.standardInput = input
    curl.standardOutput = out
    try? curl.run()
    if let body { input.fileHandleForWriting.write(Data(body.utf8)) }
    try? input.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    curl.waitUntilExit()
    guard let split = data.lastIndex(of: UInt8(ascii: "\n")) else { return (0, data) }
    return (Int(String(decoding: data[(split + 1)...], as: UTF8.self)) ?? 0, Data(data[..<split]))
}

var nextID = 1
func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
    defer { nextID += 1 }
    let message: [String: Any] = ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params]
    let body = String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self)
    let (status, data) = curl(body)
    guard status == 200, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ["httpStatus": status, "raw": String(decoding: data, as: UTF8.self)]
    }
    return reply
}

/// A tool call: its JSON text parsed, its images, and whether it failed.
func tool(_ name: String, _ arguments: [String: Any]) -> (json: [String: Any], text: String, images: [Data], isError: Bool) {
    let reply = rpc("tools/call", ["name": name, "arguments": arguments])
    let result = reply["result"] as? [String: Any] ?? [:]
    let content = result["content"] as? [[String: Any]] ?? []
    let text = content.first { $0["type"] as? String == "text" }?["text"] as? String ?? "\(reply)"
    let images = content.filter { $0["type"] as? String == "image" }.compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0) } }
    let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    return (json, text, images, result["isError"] as? Bool ?? true)
}

func decode(_ jpeg: Data?) -> CGImage? {
    guard let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

// MARK: Security over the wire

let noToken = curl("{}", headers: ["Content-Type: application/json"])
check("curl: no token is refused (401)", noToken.0 == 401, "\(noToken.0)")
let foreignOrigin = curl("{}", headers: ["@" + headerFile.path, "Origin: https://example.com"])
check("curl: a foreign Origin is refused (403)", foreignOrigin.0 == 403, "\(foreignOrigin.0)")
let rebound = curl("{}", headers: ["@" + headerFile.path, "Host: attacker.example"])
check("curl: a foreign Host is refused (403)", rebound.0 == 403, "\(rebound.0)")
check("curl: GET (no server stream) is 405", curl(nil, method: "GET").0 == 405)

// MARK: The MCP handshake

let initialize = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "curl-e2e", "version": "1"]])
check("initialize", ((initialize["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String == "catalog-editor", "\(initialize)")
let notified = curl(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
check("notifications/initialized is accepted (202)", notified.0 == 202, "\(notified.0)")
let tools = ((rpc("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
check("tools/list has the six tools", tools == ["editor_get", "editor_apply", "editor_media", "editor_view", "editor_playback", "editor_export"], "\(tools ?? [])")

// MARK: Import and edit

let imported = tool("editor_media", ["action": "import", "paths": ["a-1080p.mov", "b-1080p.mov"]])
let ids = (imported.json["media"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
check("editor_media imports both fixtures by relative path", !imported.isError && ids.count == 2, imported.text)
guard ids.count == 2 else { finish() }
let (mediaA, mediaB) = (ids[0], ids[1])
let state = tool("editor_get", [:])
let tracks = state.json["tracks"] as? [[String: Any]] ?? []
let v1 = tracks.first { $0["kind"] as? String == "video" }?["id"] as? String ?? ""
check("editor_get lists the tracks", !v1.isEmpty, state.text)

// a: [0,120) from source 0 (30 frames of tail handle), split at 60;
// b: placed at 150 from source 1 s (30 frames of head handle), moved
// back 30 to butt against a's right part at 120; a 30-frame dissolve
// centred on the cut ([105,135)); b cropped 10% left and right, and faded
// out (picture and sound) over its last 15 frames. Ends at 210.
let commands: [[String: Any]] = [
    ["op": "insertClip", "mediaID": mediaA, "track": v1, "at": 0, "duration": 120, "as": "a"],
    ["op": "splitClips", "atFrame": 60, "ids": ["$a"], "as": "aRight"],
    ["op": "insertClip", "mediaID": mediaB, "track": v1, "at": 150, "sourceIn": 1.0, "duration": 90, "as": "b"],
    ["op": "moveClips", "ids": ["$b"], "deltaFrames": -30],
    ["op": "addTransition", "track": v1, "leftClip": "$aRight", "rightClip": "$b", "kind": "crossDissolve", "duration": 30],
    ["op": "setClip", "id": "$b", "crop": ["left": 0.1, "right": 0.1]],
    ["op": "setClip", "id": "$b", "fadeOut": 15],
    ["op": "setClip", "id": "$b.audio", "fadeOut": 15],
]
let edit = tool("editor_apply", ["commands": commands, "actionName": "Agent cut"])
check("editor_apply applies the batch as one step", !edit.isError && edit.json["undoName"] as? String == "Agent cut" && edit.json["duration"] as? Int == 210, edit.text)
let after = tool("editor_get", ["tracks": [v1]])
let v1After = (after.json["tracks"] as? [[String: Any]])?.first
let clips = v1After?["clips"] as? [[String: Any]] ?? []
let transitions = v1After?["transitions"] as? [[String: Any]] ?? []
check("the timeline has three clips and the dissolve", clips.map { "\($0["start"] ?? "")-\($0["end"] ?? "")" } == ["0-60", "60-120", "120-210"]
      && transitions.first?["duration"] as? Int == 30 && transitions.first?["from"] as? Int == 105, after.text)
check("editor_get reports the crop and fade", clips.last?["fadeOut"] as? Int == 15 && (clips.last?["crop"] as? [String: Any])?["left"] as? Double == 0.1, after.text)

// MARK: Look at the result

func view(_ frame: Int) -> CGImage? {
    let result = tool("editor_view", ["frame": frame, "width": 960])
    try? result.images.first?.write(to: output.appendingPathComponent("frame-\(frame).jpg"))
    return decode(result.images.first)
}
if let image = view(30) {
    check("frame 30 shows a's frame 30, red", FixtureMedia.frameNumber(in: image) == 30 && FixtureMedia.cornerColor(in: image).r > 150,
          "read \(FixtureMedia.frameNumber(in: image).map(String.init) ?? "nothing"), \(FixtureMedia.cornerColor(in: image))")
} else { check("frame 30 renders", false) }
if let image = view(90) {
    check("frame 90 (after the split) shows a's frame 90", FixtureMedia.frameNumber(in: image) == 90,
          "read \(FixtureMedia.frameNumber(in: image).map(String.init) ?? "nothing")")
} else { check("frame 90 renders", false) }
if let image = view(120) {
    let middle = Pixels(image).color(x: image.width / 2, y: image.height * 9 / 10)
    check("frame 120 (mid-dissolve) blends red into green", middle.r > 80 && middle.g > 80 && middle.r < 190 && middle.g < 160, "\(middle)")
} else { check("frame 120 renders", false) }
if let image = view(160) {
    let pixels = Pixels(image)
    let middle = pixels.color(x: image.width / 2, y: image.height * 9 / 10), edge = pixels.color(x: image.width * 4 / 100, y: image.height / 2)
    check("frame 160 shows b, cropped 10% each side", middle.g > 120 && middle.r < 100 && edge.isClose(to: .black, tolerance: 30), "middle \(middle), edge \(edge)")
} else { check("frame 160 renders", false) }
if let image = view(209) {
    let middle = Pixels(image).color(x: image.width / 2, y: image.height * 9 / 10)
    check("the last frame has faded almost to black", middle.luma < 40, "\(middle)")
} else { check("frame 209 renders", false) }
let sheet = tool("editor_view", ["from": 0, "to": 209, "count": 8])
try? sheet.images.first?.write(to: output.appendingPathComponent("sheet.jpg"))
check("a contact sheet comes back", !sheet.isError && decode(sheet.images.first) != nil && (sheet.json["frames"] as? [Any])?.count == 8, sheet.text)

// MARK: The timeline in the window

let reveal = tool("editor_playback", ["action": "reveal", "from": 90, "to": 150])
check("editor_playback reveal reaches the timeline", !reveal.isError && !reveal.text.contains("nothing was revealed"), reveal.text)
let timelineLines = (try? String(contentsOf: timelineLog, encoding: .utf8)) ?? ""
check("the batch animates into the timeline (an outside change)", timelineLines.contains("change Agent cut (edit) animated"), timelineLines)
if let snapshotPath {
    // The app captures its window 25 s after launch; keep the edit on screen until then.
    let until = Date().addingTimeInterval(40)
    while !FileManager.default.fileExists(atPath: snapshotPath), Date() < until { usleep(250_000) }
    check("snapshot of the window after the batch", FileManager.default.fileExists(atPath: snapshotPath))
}

// MARK: Undo

let undone = tool("editor_apply", ["undo": true])
let reverted = tool("editor_get", [:])
let duration = (reverted.json["project"] as? [String: Any])?["duration"] as? Int
check("one undo reverts the whole batch", !undone.isError && undone.json["undone"] as? String == "Agent cut" && duration == 0
      && (reverted.json["media"] as? [Any])?.count == 2, undone.text + " / " + reverted.text)
// The file follows (autosave after a second).
usleep(1_800_000)
let saved = try? ProjectFile.read(projectURL).project
check("the project file autosaved the undone state", saved?.duration == 0 && saved?.media.count == 2)

finish()
