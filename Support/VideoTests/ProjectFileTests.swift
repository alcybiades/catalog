import Foundation

/// Decodes `json` as a `.cve` file in `folder`, expecting a problem at `path`.
@MainActor
func expectFileProblem(_ name: String, _ json: String, at path: String, containing fragment: String = "", folder: URL) {
    do {
        _ = try ProjectFile.decode(Data(json.utf8), fileURL: folder.appendingPathComponent("bad.cve"))
        check(name, false, "decoded without a problem")
    } catch let problem as ProjectFile.Problem {
        check(name, problem.path == path && (fragment.isEmpty || problem.message.contains(fragment)), "\(problem.path): \(problem.message)")
    } catch {
        check(name, false, "\(error)")
    }
}

@MainActor
func runProjectFileTests(in directory: URL) {
    print("— Project file")
    let folder = directory.appendingPathComponent("Project", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("Edit.cve")
    let inside = MediaRef(id: "in", path: folder.appendingPathComponent("Media/shot one.mov").path, kind: .video, duration: 10,
                          size: PixelSize(width: 1920, height: 1080), fps: 29.97)
    let outside = MediaRef(id: "out", path: "/Volumes/Archive/tone.wav", kind: .audio, duration: 10)

    var project = testProject(media: [inside, outside])
    edit(&project, .insertClip(mediaID: "in", track: "V1", at: 0, sourceIn: RationalTime(value: 1001, timescale: 30000), duration: 100))
    edit(&project, .insertClip(mediaID: "in", track: "V1", at: 100, sourceIn: RationalTime(seconds: 5), duration: 100))
    edit(&project, .insertClip(mediaID: "out", track: "A2", at: 0, duration: 60))
    let v = project.track("V1")!.clips
    edit(&project, .setClip(id: v[0].id, properties: ClipProperties(volume: -3, fadeIn: 5, opacity: 0.8, crop: Crop(left: 0.1, bottom: 0.2), rotation: 15)))
    edit(&project, .addTransition(track: "V1", leftClip: v[0].id, rightClip: v[1].id, duration: 10))
    edit(&project, .setTrack(id: "V2", properties: TrackProperties(hidden: true, locked: true)))
    edit(&project, .setSettings(fps: .fps29_97))

    do {
        let data = try ProjectFile.encode(project, fileURL: file)
        let text = String(decoding: data, as: UTF8.self)
        check("media under the project's folder is stored relative", text.contains(#""path" : "Media/shot one.mov""#))
        check("media elsewhere keeps its absolute path", text.contains(#""path" : "/Volumes/Archive/tone.wav""#))
        check("keys are sorted", text.range(of: "\"audioTracks\"")!.lowerBound < text.range(of: "\"media\"")!.lowerBound
              && text.range(of: "\"media\"")!.lowerBound < text.range(of: "\"settings\"")!.lowerBound)
        check("the file is pretty-printed and ends with a newline", text.contains("\n  \"settings\" : {") && text.hasSuffix("}\n"))
        check("default-valued clip fields are left out", !text.contains("\"scale\"") && !text.contains("\"enabled\"") && text.contains("\"rotation\" : 15"))
        check("fractional frame rates are written as fractions", text.contains(#""fps" : "30000/1001""#))
        try data.write(to: file)
        let contents = try ProjectFile.read(file)
        check("a project round-trips through its file", contents.project == project)
        check("a current file isn't read-only", !contents.isReadOnly)
        check("encoding is stable", try ProjectFile.encode(contents.project, fileURL: file) == data)
        let moved = directory.appendingPathComponent("Moved/Edit.cve")
        let relocated = try ProjectFile.decode(data, fileURL: moved)
        check("relative paths follow the project folder", relocated.project.media(inside.id)?.path == directory.appendingPathComponent("Moved/Media/shot one.mov").path)
        let untitled = try ProjectFile.encode(project, fileURL: nil)
        check("without a file, paths stay absolute", String(decoding: untitled, as: UTF8.self).contains(inside.path))
    } catch {
        check("project file round trip", false, "\(error)")
    }

    // Hand-written files may leave defaults out and carry keys we don't know.
    let handWritten = """
    {
      "comment": "made by hand",
      "settings": {"fps": 25, "width": 1280, "height": 720, "grading": "warm"},
      "media": [{"id": "m", "path": "clip.mov", "kind": "video", "duration": 4, "camera": "A"}],
      "videoTracks": [{"id": "v1", "name": "V1", "color": "teal",
        "clips": [{"id": "c2", "mediaID": "m", "start": 50, "duration": 25, "label": "second"},
                  {"id": "c1", "mediaID": "m", "start": 0, "duration": 50, "sourceIn": 1, "label": "first"}]}],
      "audioTracks": []
    }
    """
    do {
        let contents = try ProjectFile.decode(Data(handWritten.utf8), fileURL: file)
        let clips = contents.project.videoTracks[0].clips
        check("a hand-written file decodes with defaults", contents.project.version == 1 && contents.project.settings.sampleRate == 48_000
              && clips.first?.opacity == 1 && contents.project.media[0].hasAudio)
        check("clips are put in timeline order", clips.map(\.id) == ["c1", "c2"])
        check("sourceIn may be written in seconds", clips[0].sourceIn.seconds == 1)
        var edited = contents.project
        edit(&edited, .deleteClips(ids: ["c2"]))
        let text = String(decoding: try ProjectFile.encode(edited, fileURL: file, unknownFields: contents.unknownFields), as: UTF8.self)
        check("unknown keys survive a rewrite", text.contains("\"comment\" : \"made by hand\"") && text.contains("\"grading\" : \"warm\"")
              && text.contains("\"camera\" : \"A\"") && text.contains("\"color\" : \"teal\"") && text.contains("\"label\" : \"first\""))
        check("unknown keys of a removed clip go with it", !text.contains("second"))
    } catch {
        check("hand-written file", false, "\(error)")
    }

    // Bad files name where they're wrong.
    let base = #""media": [{"id": "m", "path": "a.mov", "kind": "video", "duration": 4}]"#
    expectFileProblem("not JSON", "{nope", at: "$", containing: "not valid JSON", folder: folder)
    expectFileProblem("missing field", #"{\#(base), "videoTracks": [{"id": "v", "clips": [{"id": "c", "mediaID": "m", "start": 0}]}]}"#,
                      at: "$.videoTracks[0].clips[0]", containing: "missing \"duration\"", folder: folder)
    expectFileProblem("wrong type", #"{\#(base), "videoTracks": [{"id": "v", "clips": [{"id": "c", "mediaID": "m", "start": "x", "duration": 1}]}]}"#,
                      at: "$.videoTracks[0].clips[0].start", containing: "whole number", folder: folder)
    expectFileProblem("overlapping clips", #"{\#(base), "videoTracks": [{"id": "v", "clips": [{"id": "a", "mediaID": "m", "start": 0, "duration": 30}, {"id": "b", "mediaID": "m", "start": 20, "duration": 30}]}]}"#,
                      at: "$.videoTracks[0].clips[1]", containing: "overlaps clip a", folder: folder)
    expectFileProblem("unknown media", #"{\#(base), "audioTracks": [{"id": "a", "clips": [{"id": "c", "mediaID": "zzz", "start": 0, "duration": 30}]}]}"#,
                      at: "$.audioTracks[0].clips[0].mediaID", containing: "zzz", folder: folder)
    expectFileProblem("past the media's end", #"{\#(base), "videoTracks": [{"id": "v", "clips": [{"id": "c", "mediaID": "m", "start": 0, "duration": 300}]}]}"#,
                      at: "$.videoTracks[0].clips[0].duration", containing: "past the end", folder: folder)
    expectFileProblem("duplicate ids", #"{\#(base), "videoTracks": [{"id": "v", "clips": []}, {"id": "v", "clips": []}]}"#,
                      at: "$.videoTracks[1].id", containing: "duplicate", folder: folder)
    expectFileProblem("transition without adjacent clips", #"{\#(base), "videoTracks": [{"id": "v", "clips": [{"id": "a", "mediaID": "m", "start": 0, "duration": 30}], "transitions": [{"id": "t", "kind": "dipToBlack", "duration": 4, "leftClip": "a", "rightClip": "b"}]}]}"#,
                      at: "$.videoTracks[0].transitions[0]", containing: "adjacent", folder: folder)
    expectFileProblem("odd frame size", #"{"settings": {"width": 1001}}"#, at: "$.settings.width", containing: "even", folder: folder)
    expectFileProblem("bad frame rate", #"{"settings": {"fps": 17.5}}"#, at: "$.settings.fps", containing: "29.97", folder: folder)
    expectFileProblem("bad version", #"{"version": 0}"#, at: "$.version", folder: folder)
    expectFileProblem("non-numeric version", #"{"version": "two"}"#, at: "$.version", folder: folder)

    // A newer file opens read-only; it is still read where it can be.
    if let newer = try? ProjectFile.decode(Data(#"{"version": 7, "settings": {"fps": 24}, "futureThing": {"a": 1}}"#.utf8), fileURL: file) {
        check("a newer version opens read-only", newer.isReadOnly && newer.newerVersion == 7 && newer.project.settings.fps == .fps24)
    } else {
        check("a newer version opens read-only", false)
    }

    // ProjectDiff names what changed.
    var before = testProject(media: [tenSeconds])
    edit(&before, .insertClip(mediaID: "m10", track: "V1", at: 0, duration: 100))
    var after = before
    let clip = before.track("V1")!.clips[0].id
    edit(&after, .moveClips(ids: [clip], deltaFrames: 0, toTrack: "V2"))
    edit(&after, .setTrack(id: "A2", properties: TrackProperties(muted: true)))
    let added = edit(&after, .addTrack(kind: .video))!.created[0]
    let diff = ProjectDiff(from: before, to: after)
    check("a diff sees a clip change tracks", diff.changed(.clip) == [clip])
    check("a diff sees track property changes and new tracks", diff.changed(.track) == ["A2"] && diff.added(.track) == [added])
    check("an unchanged project has an empty diff", ProjectDiff(from: after, to: after).isEmpty)
}
