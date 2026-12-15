import AppKit
import AVFoundation

/// The FCPXML writer and the Resolve / Final Cut Pro handoff: exact time
/// arithmetic, golden XML for a set of timelines, DTD validity (when a DTD
/// is installed), a round trip that re-derives every clip's timeline
/// position from the XML for random projects, and the handoff's files,
/// collecting, probing and agent tool.
@MainActor
func runInterchangeTests() {
    print("— Interchange (FCPXML)")
    runExactTimeTests()
    runGoldenTests()
    runReportTests()
    runRoundTripTests()
}

@MainActor
func runHandoffTests(_ fixtures: [String: Fixture], directory: URL) async {
    print("— Handoff")
    await runHandoffFileTests(fixtures, directory: directory)
    await runTimecodeProbeTests(directory: directory)
    await runHandoffToolTests(fixtures, directory: directory)
}

// MARK: - Exact time

/// A small deterministic generator (SplitMix64), so failures reproduce.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor
private func runExactTimeTests() {
    var random = SeededRandom(7)
    let denominators: [Int64] = [1, 24, 25, 30, 48_000, 24_000, 30_000, 60_000, 90_000, 1_000_000, 600]
    var problems: [String] = []
    for _ in 0..<2000 {
        let a = ExactTime(Int64.random(in: -5_000_000...5_000_000, using: &random), denominators.randomElement(using: &random)!)
        let b = ExactTime(Int64.random(in: -5_000_000...5_000_000, using: &random), denominators.randomElement(using: &random)!)
        if (a + b) - b != a { problems.append("(\(a)+\(b))-\(b)") }
        if a + b != b + a { problems.append("\(a)+\(b) commutes") }
        if ExactTime.gcd(a.num, a.den) > 1 { problems.append("\(a) not reduced") }
        if abs(a.seconds - b.seconds) > 1e-6, (a < b) != (a.seconds < b.seconds) { problems.append("\(a) < \(b)") }
        if ExactTime.parse(a.fcpxml(timescale: 30_000)) != a { problems.append("parse \(a.fcpxml(timescale: 30_000))") }
    }
    check("exact time: sums, order and FCPXML text round-trip for 2000 random pairs", problems.isEmpty, problems.prefix(5).joined(separator: "; "))

    problems = []
    for rate in FrameRate.standard {
        for _ in 0..<300 {
            let n = Int.random(in: 0...2_000_000, using: &random), m = Int.random(in: 0...2_000_000, using: &random)
            let sum = ExactTime(frames: n, at: rate) + ExactTime(frames: m, at: rate)
            if sum != ExactTime(frames: n + m, at: rate) { problems.append("\(rate) \(n)+\(m)") }
            if !sum.isOnFrame(of: rate) { problems.append("\(rate) \(n + m) off frame") }
            // Equal to the CMTime the engine uses, exactly.
            let cm = rate.time(ofFrame: n)
            if ExactTime(RationalTime(cm)) != ExactTime(frames: n, at: rate) { problems.append("\(rate) \(n) vs CMTime") }
        }
    }
    check("exact time: frames at every standard rate add without drift and match CMTime", problems.isEmpty, problems.prefix(5).joined(separator: "; "))

    // An hour of 29.97 is still exact, written over the project's timescale.
    check("exact time: frame 107892 at 29.97 is 107999892/30000s", ExactTime(frames: 107_892, at: .fps29_97).fcpxml(timescale: 30_000) == "107999892/30000s",
          ExactTime(frames: 107_892, at: .fps29_97).fcpxml(timescale: 30_000))
    check("exact time: whole seconds read as Ns", ExactTime(frames: 90, at: .fps30).fcpxml(timescale: 30) == "3s"
          && ExactTime(frames: 2, at: .fps30).fcpxml(timescale: 30) == "2/30s" && ExactTime(1, 25).fcpxml(timescale: 30) == "1/25s")
    check("exact time: a source time on another clock is kept exact", (ExactTime(RationalTime(value: 1001, timescale: 30_000)) + ExactTime(frames: 1, at: .fps25)).fcpxml() == "2201/30000s")
    check("exact time: frame boundaries", ExactTime(1001, 30_000).isOnFrame(of: .fps29_97) && !ExactTime(1, 30).isOnFrame(of: .fps29_97)
          && ExactTime(1, 25).isOnFrame(of: .fps25) && !ExactTime(1, 25).isOnFrame(of: .fps24))
    check("interchange numbers: plain decimals", interchangeNumber(0.5) == "0.5" && interchangeNumber(-0.0000001) == "0"
          && interchangeNumber(88.888888888) == "88.888889" && interchangeNumber(-90) == "-90" && interchangeNumber(1e-7) == "0")
}

// MARK: - Fixture timelines

private let golden = (
    a: MediaRef(id: "a", path: "/Media/A cam.mov", kind: .video, duration: 10, size: PixelSize(width: 1920, height: 1080), fps: 30),
    b: MediaRef(id: "b", path: "/Media/B & more.mov", kind: .video, duration: 8, size: PixelSize(width: 1280, height: 720), fps: 25),
    still: MediaRef(id: "still", path: "/Media/still.png", kind: .image, size: PixelSize(width: 800, height: 600)),
    music: MediaRef(id: "music", path: "/Media/music.wav", kind: .audio, duration: 20)
)

private func clip(_ id: String, _ media: String, _ start: Int, _ duration: Int, _ sourceIn: RationalTime = .zero, link: String? = nil,
                  _ configure: (inout Clip) -> Void = { _ in }) -> Clip {
    var clip = Clip(id: id, mediaID: media, start: start, duration: duration, sourceIn: sourceIn, linkID: link)
    configure(&clip)
    return clip
}

/// 30 fps: V1 picture with linked sound (merged into one clip each), a
/// dissolve, a gap and a trailing gap; a transformed still over the cut
/// on V2; music with level and fades on A2.
func interchangeBasicProject() -> Project {
    let second = RationalTime(value: 1, timescale: 1)
    let v1 = Track(id: "V1", name: "V1", clips: [
        clip("v1a", "a", 0, 60, second, link: "L1"),
        clip("v1b", "b", 60, 60, RationalTime(value: 25, timescale: 25), link: "L2"),
        clip("v1c", "a", 150, 30, .zero, link: "L3"),
    ], transitions: [Transition(id: "tv", duration: 10, leftClip: "v1a", rightClip: "v1b")])
    let a1 = Track(id: "A1", name: "A1", clips: [
        clip("a1a", "a", 0, 60, second, link: "L1"),
        clip("a1b", "b", 60, 60, RationalTime(value: 25, timescale: 25), link: "L2") { $0.volume = -3 },
        clip("a1c", "a", 150, 30, .zero, link: "L3"),
    ], transitions: [Transition(id: "ta", duration: 10, leftClip: "a1a", rightClip: "a1b")])
    let v2 = Track(id: "V2", name: "V2", clips: [
        clip("s1", "still", 30, 45) { $0.opacity = 0.5; $0.position = Offset(x: 0.25, y: -0.1); $0.scale = 0.5; $0.rotation = 90 },
    ])
    let a2 = Track(id: "A2", name: "A2", clips: [
        clip("m1", "music", 0, 200) { $0.volume = -6; $0.fadeIn = 15; $0.fadeOut = 30 },
    ])
    return Project(settings: Settings(width: 1920, height: 1080, fps: .fps30), media: [golden.a, golden.b, golden.still, golden.music],
                   videoTracks: [v1, v2], audioTracks: [a1, a2])
}

/// 29.97 NTSC with a camera file starting at 01:00:00;00 timecode: a dip to
/// black and a crop on V1, unmerged links (the sound is longer), a
/// dissolve between overlays on V2 (a connected storyline) with a disabled
/// clip, a hidden locked V3, a renamed track and a muted A2.
func interchangeNTSCProject() -> Project {
    let cam = MediaRef(id: "cam", path: "/Volumes/Shoot/Day 1/C0001.MP4", kind: .video, duration: 20.02,
                       size: PixelSize(width: 1920, height: 1080), fps: 29.97)
    let uhd = MediaRef(id: "uhd", path: "/Volumes/Shoot/Drone.mov", kind: .video, duration: 10.01,
                       size: PixelSize(width: 3840, height: 2160), fps: 59.94, hasAudio: false)
    let v1 = Track(id: "V1", name: "V1", clips: [
        clip("c1", "cam", 0, 100, RationalTime(value: 10_010, timescale: 30_000), link: "L1"),
        clip("c2", "cam", 100, 50, RationalTime(value: 200_200, timescale: 30_000)) { $0.fadeOut = 10; $0.crop = Crop(left: 0.1, right: 0.1) },
    ], transitions: [Transition(id: "dip", kind: .dipToBlack, duration: 20, leftClip: "c1", rightClip: "c2")])
    let v2 = Track(id: "V2", name: "Overlays", clips: [
        clip("d1", "uhd", 20, 40, RationalTime(value: 6006, timescale: 60_000)),
        clip("d2", "uhd", 60, 40, RationalTime(value: 120_120, timescale: 60_000)) { $0.enabled = false },
    ], transitions: [Transition(id: "dx", duration: 10, leftClip: "d1", rightClip: "d2")])
    let v3 = Track(id: "V3", name: "V3", clips: [clip("d3", "uhd", 0, 30)], hidden: true, locked: true)
    let a1 = Track(id: "A1", name: "A1", clips: [
        clip("x1", "cam", 0, 120, RationalTime(value: 10_010, timescale: 30_000), link: "L1") { $0.volume = 3 },
    ])
    let a2 = Track(id: "A2", name: "A2", clips: [clip("x2", "cam", 10, 30)], muted: true)
    return Project(settings: Settings(width: 1920, height: 1080, fps: .fps29_97), media: [cam, uhd],
                   videoTracks: [v1, v2, v3], audioTracks: [a1, a2])
}

/// The camera file's 01:00:00;00 start: 107892 frames (drop frame) of 1001/30000 s.
let interchangeCamTimecode = RationalTime(value: 107_892 * 1001, timescale: 30_000)

/// 23.976 with 25 fps media and a dissolve at the very start of the
/// timeline; sound only past the end of V1, on the trailing gap.
func interchangeHeadProject() -> Project {
    let pal = MediaRef(id: "pal", path: "/Media/pal.mov", kind: .video, duration: 4, size: PixelSize(width: 1920, height: 1080), fps: 25, hasAudio: false)
    let vo = MediaRef(id: "vo", path: "/Media/voice over.m4a", kind: .audio, duration: 3)
    let v1 = Track(id: "V1", name: "V1", clips: [
        clip("p1", "pal", 0, 5, RationalTime(value: 1, timescale: 5)),
        clip("p2", "pal", 5, 35, RationalTime(value: 2, timescale: 1)),
    ], transitions: [Transition(id: "t0", duration: 10, leftClip: "p1", rightClip: "p2")])
    let a1 = Track(id: "A1", name: "A1", clips: [clip("vo1", "vo", 48, 24) { $0.fadeIn = 6 }])
    return Project(settings: Settings(width: 1920, height: 1080, fps: .fps23_976), media: [pal, vo],
                   videoTracks: [v1, Track(id: "V2", name: "V2")], audioTracks: [a1])
}

// MARK: - Golden XML

private let basicXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>

<fcpxml version="1.10">
    <resources>
        <format id="r1" name="FFVideoFormat1080p30" frameDuration="1/30s" width="1920" height="1080"/>
        <asset id="r2" name="A cam" start="0s" duration="10s" hasVideo="1" format="r1" hasAudio="1" videoSources="1" audioSources="1">
            <media-rep kind="original-media" src="file:///Media/A%20cam.mov"/>
        </asset>
        <format id="r3" name="FFVideoFormat720p25" frameDuration="1/25s" width="1280" height="720"/>
        <asset id="r4" name="B &amp; more" start="0s" duration="8s" hasVideo="1" format="r3" hasAudio="1" videoSources="1" audioSources="1">
            <media-rep kind="original-media" src="file:///Media/B%20&amp;%20more.mov"/>
        </asset>
        <format id="r5" name="FFVideoFormatRateUndefined" width="800" height="600"/>
        <asset id="r6" name="still" start="0s" duration="0s" hasVideo="1" format="r5" videoSources="1">
            <media-rep kind="original-media" src="file:///Media/still.png"/>
        </asset>
        <asset id="r7" name="music" start="0s" duration="20s" hasAudio="1" audioSources="1">
            <media-rep kind="original-media" src="file:///Media/music.wav"/>
        </asset>
        <effect id="r8" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
        <effect id="r9" name="Audio Crossfade" uid="FFAudioTransition"/>
    </resources>
    <library>
        <event name="Catalog">
            <project name="Basic">
                <sequence format="r1" duration="200/30s" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                    <spine>
                        <asset-clip ref="r2" offset="0s" name="A cam" start="1s" duration="2s">
                            <asset-clip ref="r7" lane="-2" offset="1s" name="music" start="0s" duration="200/30s">
                                <adjust-volume amount="-6dB">
                                    <param name="amount">
                                        <fadeIn type="linear" duration="15/30s"/>
                                        <fadeOut type="linear" duration="1s"/>
                                    </param>
                                </adjust-volume>
                            </asset-clip>
                            <video ref="r6" lane="1" offset="2s" name="still" start="0s" duration="45/30s">
                                <adjust-transform position="44.444444 10" scale="0.5 0.5" rotation="-90"/>
                                <adjust-blend amount="0.5"/>
                            </video>
                        </asset-clip>
                        <transition name="Cross Dissolve" offset="55/30s" duration="10/30s">
                            <filter-video ref="r8" name="Cross Dissolve"/>
                            <filter-audio ref="r9" name="Audio Crossfade"/>
                        </transition>
                        <asset-clip ref="r4" offset="2s" name="B &amp; more" start="1s" duration="2s">
                            <adjust-volume amount="-3dB"/>
                        </asset-clip>
                        <gap name="Gap" offset="4s" start="4s" duration="1s"/>
                        <asset-clip ref="r2" offset="5s" name="A cam" start="0s" duration="1s"/>
                        <gap name="Gap" offset="6s" start="6s" duration="20/30s"/>
                    </spine>
                </sequence>
            </project>
        </event>
    </library>
</fcpxml>

"""

@MainActor
private func runGoldenTests() {
    let basic = FCPXMLWriter.write(interchangeBasicProject(), options: .init(projectName: "Basic"))
    checkXML("golden: linked picture and sound as one clip, a dissolve, gaps, a still and music connected", basic.xml, basicXML)
    check("golden: the basic timeline reports only notes", basic.report.items(.dropped).isEmpty && basic.report.items(.approximated).isEmpty,
          basic.report.lines.joined(separator: " | "))

    let ntsc = FCPXMLWriter.write(interchangeNTSCProject(), options: .init(projectName: "Day 1", assets: ["cam": .init(timecodeStart: interchangeCamTimecode, audioChannels: 2, audioRate: 48_000)]))
    checkXML("golden: 29.97 with timecode, a dip, a crop, unmerged links, a connected storyline, hidden and muted tracks", ntsc.xml, ntscXML)

    let head = FCPXMLWriter.write(interchangeHeadProject(), options: .init(projectName: "Head"))
    checkXML("golden: 23.976 with 25 fps media, a dissolve at the head, sound on the trailing gap", head.xml, headXML)

    for (name, xml) in [("basic", basic.xml), ("ntsc", ntsc.xml), ("head", head.xml)] {
        if let problem = validateFCPXML(xml) { check("golden: \(name) is valid FCPXML", false, problem) }
        else if fcpxmlDTD != nil { check("golden: \(name) validates against the FCPXML 1.10 DTD", true) }
    }
    if fcpxmlDTD == nil { print("NOTE no FCPXMLv1_10.dtd found (Final Cut Pro or iMovie); only structural checks ran") }
}

/// Compares XML line by line, naming the first difference.
@MainActor
private func checkXML(_ name: String, _ actual: String, _ expected: String) {
    guard actual != expected else { check(name, true); return }
    let a = actual.components(separatedBy: "\n"), e = expected.components(separatedBy: "\n")
    let index = (0..<min(a.count, e.count)).first { a[$0] != e[$0] } ?? min(a.count, e.count)
    let got = index < a.count ? a[index] : "<end>", want = index < e.count ? e[index] : "<end>"
    check(name, false, "line \(index + 1): got\n\(got)\nexpected\n\(want)")
}

/// The FCPXML 1.10 DTD, from Final Cut Pro or iMovie if either is installed.
let fcpxmlDTD: URL? = {
    let suffix = "Contents/Frameworks/Interchange.framework/Versions/A/Resources/FCPXMLv1_10.dtd"
    let apps = ["/Applications/Final Cut Pro.app", "/Applications/Final Cut Pro Trial.app", "/Applications/iMovie.app"]
    return apps.map { URL(fileURLWithPath: $0).appendingPathComponent(suffix) }.first { FileManager.default.fileExists(atPath: $0.path) }
}()

/// Nil when `xml` is well formed, has the expected root, and (with a DTD
/// installed) validates against it; else what's wrong.
func validateFCPXML(_ xml: String) -> String? {
    let document: XMLDocument
    do { document = try XMLDocument(xmlString: xml, options: []) } catch { return "not well formed: \(error.localizedDescription)" }
    guard let root = document.rootElement(), root.name == "fcpxml", root.attribute(forName: "version")?.stringValue == FCPXMLWriter.version else {
        return "root isn't <fcpxml version=\"\(FCPXMLWriter.version)\">"
    }
    guard let dtdURL = fcpxmlDTD else { return nil }
    do {
        let dtd = try XMLDTD(contentsOf: dtdURL, options: [])
        dtd.name = "fcpxml"
        document.dtd = dtd
        try document.validate()
        return nil
    } catch {
        return "DTD: \(error.localizedDescription)"
    }
}

// MARK: - Report

@MainActor
private func runReportTests() {
    let ntsc = FCPXMLWriter.write(interchangeNTSCProject()).report
    let text = ntsc.lines.joined(separator: "\n")
    check("report: names the renamed track and the lock as dropped", ntsc.items(.dropped).contains { $0.message.contains("“Overlays”") }
          && ntsc.items(.dropped).contains { $0.message.contains("locks (V3)") }, text)
    check("report: hidden and muted tracks are written disabled", ntsc.items(.approximated).contains { $0.message.contains("Hidden track V3") }
          && ntsc.items(.approximated).contains { $0.message.contains("Muted track A2") }, text)
    check("report: dips become fades, unmerged links are separate", ntsc.items(.approximated).contains { $0.message.hasPrefix("Dip to black: 2 clip edges") }
          && ntsc.items(.approximated).contains { $0.message.contains("1 linked video/audio group") }, text)
    check("report: other frame rates are noted", ntsc.items(.note).contains { $0.message.contains("59.94") || $0.message.contains("60000/1001") }, text)
    check("report: lines put losses first", ntsc.lines.first?.hasPrefix("dropped:") == true, text)

    // A crop without a known media size can't be expressed.
    var project = interchangeBasicProject()
    project.media[2].size = .zero
    project.videoTracks[1].clips[0].crop = Crop(left: 0.2)
    let cropped = FCPXMLWriter.write(project).report
    check("report: a crop without a media size is dropped, and said so", cropped.items(.dropped).contains { $0.message.hasPrefix("Crop on 1 clip") })

    // An unusual audio rate falls back to 48k, said so.
    project = interchangeBasicProject()
    project.settings.sampleRate = 22_050
    let odd = FCPXMLWriter.write(project)
    check("report: an audio rate FCPXML can't name is approximated", odd.xml.contains("audioRate=\"48k\"") && odd.report.items(.approximated).contains { $0.message.contains("22050") })

    // A fade beside a dip on sound keeps the longer.
    project = interchangeNTSCProject()
    project.audioTracks[0].clips = [clip("y1", "cam", 0, 100, link: nil) { $0.fadeOut = 4 }, clip("y2", "cam", 100, 50)]
    project.audioTracks[0].transitions = [Transition(id: "adip", kind: .dipToBlack, duration: 20, leftClip: "y1", rightClip: "y2")]
    let both = FCPXMLWriter.write(project)
    check("report: a sound fade beside a dip keeps the longer and says so", both.report.items(.approximated).contains { $0.message.contains("1 audio fade") }
          && both.xml.contains("<fadeOut type=\"linear\" duration=\"10010/30000s\"/>"))
}

// MARK: - Round trip

/// A clip element placed on the timeline, re-derived from the XML alone.
private struct Placed: Hashable, CustomStringConvertible {
    var lane: Int
    var start: ExactTime
    var duration: ExactTime
    var source: ExactTime
    var path: String
    var enabled: Bool
    var picture: Bool
    var sound: Bool
    var description: String { "lane \(lane) @\(start) +\(duration) src \(source) \(URL(fileURLWithPath: path).lastPathComponent)\(enabled ? "" : " off") \(picture ? "V" : "")\(sound ? "A" : "")" }
}

/// Every clip and transition in an FCPXML document with its absolute
/// timeline position, following FCPXML's rules: a primary-storyline item is
/// at its offset; a connected item at its parent's position plus its offset
/// less the parent's start; a connected storyline's items at the
/// storyline's position plus their offsets (its clock starts at zero).
private func placements(_ xml: String) -> (clips: [Placed], transitions: [(lane: Int, start: ExactTime, duration: ExactTime)])? {
    guard let document = try? XMLDocument(xmlString: xml, options: []), let root = document.rootElement() else { return nil }
    var assets: [String: (path: String, video: Bool, audio: Bool)] = [:]
    for asset in (try? root.nodes(forXPath: "resources/asset")) as? [XMLElement] ?? [] {
        let src = (asset.elements(forName: "media-rep").first?.attribute(forName: "src")?.stringValue).flatMap(URL.init(string:))?.path ?? ""
        assets[asset.attribute(forName: "id")?.stringValue ?? ""] = (src, asset.attribute(forName: "hasVideo")?.stringValue == "1",
                                                                     asset.attribute(forName: "hasAudio")?.stringValue == "1")
    }
    func time(_ element: XMLElement, _ name: String) -> ExactTime {
        element.attribute(forName: name)?.stringValue.flatMap(ExactTime.parse) ?? .zero
    }
    var clips: [Placed] = [], transitions: [(Int, ExactTime, ExactTime)] = []
    func visit(_ element: XMLElement, at position: ExactTime, lane: Int) {
        let start = time(element, "start")
        if element.name == "asset-clip" || element.name == "video" {
            let asset = assets[element.attribute(forName: "ref")?.stringValue ?? ""] ?? ("?", false, false)
            let enable = element.attribute(forName: "srcEnable")?.stringValue ?? "all"
            clips.append(Placed(lane: lane, start: position, duration: time(element, "duration"), source: start, path: asset.path,
                                enabled: element.attribute(forName: "enabled")?.stringValue != "0",
                                picture: asset.video && enable != "audio", sound: asset.audio && enable != "video"))
        }
        for child in element.children?.compactMap({ $0 as? XMLElement }) ?? [] {
            guard let laneText = child.attribute(forName: "lane")?.stringValue, let childLane = Int(laneText) else { continue }
            let childPosition = position + time(child, "offset") - start
            if child.name == "spine" {
                walkSpine(child, origin: childPosition, lane: childLane)
            } else {
                visit(child, at: childPosition, lane: childLane)
            }
        }
    }
    func walkSpine(_ spine: XMLElement, origin: ExactTime, lane: Int) {
        for child in spine.children?.compactMap({ $0 as? XMLElement }) ?? [] {
            let position = origin + time(child, "offset")
            if child.name == "transition" { transitions.append((lane, position, time(child, "duration"))) } else { visit(child, at: position, lane: lane) }
        }
    }
    guard let spine = ((try? root.nodes(forXPath: "library/event/project/sequence/spine")) as? [XMLElement])?.first else { return nil }
    walkSpine(spine, origin: .zero, lane: 0)
    return (clips, transitions.map { (lane: $0.0, start: $0.1, duration: $0.2) })
}

/// Random projects through the reducer, as a person or agent might build them.
private func randomProject(_ random: inout SeededRandom) -> Project {
    let rates = FrameRate.standard
    let fps = rates.randomElement(using: &random)!
    var media: [MediaRef] = []
    for index in 0..<4 {
        let rate = rates.randomElement(using: &random)!
        media.append(MediaRef(id: "m\(index)", path: "/Media/clip \(index).mov", kind: .video, duration: Double(Int.random(in: 4...12, using: &random)),
                              size: PixelSize(width: 1920, height: 1080), fps: rate.framesPerSecond, hasAudio: index != 3))
    }
    media.append(MediaRef(id: "still", path: "/Media/still.png", kind: .image, size: PixelSize(width: 640, height: 480)))
    media.append(MediaRef(id: "tone", path: "/Media/tone.wav", kind: .audio, duration: 15))
    var project = Project(settings: Settings(width: 1920, height: 1080, fps: fps), media: media,
                          videoTracks: [Track(id: "V1", name: "V1"), Track(id: "V2", name: "V2"), Track(id: "V3", name: "V3")],
                          audioTracks: [Track(id: "A1", name: "A1"), Track(id: "A2", name: "A2")])
    let tracks = ["V1", "V1", "V1", "V2", "V3", "A1", "A2"]
    let perSecond = Int(fps.framesPerSecond.rounded())
    for _ in 0..<Int.random(in: 3...14, using: &random) {
        let track = tracks.randomElement(using: &random)!
        let id = track.hasPrefix("A") ? ["m0", "m1", "tone"].randomElement(using: &random)! : media.randomElement(using: &random)!.id
        guard track.hasPrefix("V") || id != "still" else { continue }
        let sourceIn = media.first { $0.id == id }!.kind == .image ? nil
            : RationalTime(value: Int64.random(in: 0...3000, using: &random), timescale: [30_000, 25, 24_000, 600, 60_000].randomElement(using: &random)!)
        let command = EditCommand.insertClip(mediaID: id, track: track, at: Int.random(in: 0...(perSecond * 12), using: &random), sourceIn: sourceIn,
                                             duration: Int.random(in: 1...(perSecond * 3), using: &random),
                                             mode: Bool.random(using: &random) ? .overwrite : .insert,
                                             withLinkedAudio: Bool.random(using: &random), audioTrack: Bool.random(using: &random) ? "A2" : nil)
        if let result = try? project.applying(command) { project = result.project }
    }
    // Dissolves and dips on some cuts, fades, a few properties, a split, a trim.
    for address in project.trackAddresses {
        let clips = project[track: address].clips
        for (left, right) in zip(clips, clips.dropFirst()) where left.end == right.start && Bool.random(using: &random) {
            let kind: TransitionKind = Bool.random(using: &random) ? .crossDissolve : .dipToBlack
            let command = EditCommand.addTransition(track: project[track: address].id, leftClip: left.id, rightClip: right.id, kind: kind,
                                                    duration: Int.random(in: 2...20, using: &random), withLinkedAudio: Bool.random(using: &random))
            if let result = try? project.applying(command) { project = result.project }
        }
        for clip in clips where Int.random(in: 0..<4, using: &random) == 0 {
            var properties = ClipProperties()
            properties.fadeIn = Int.random(in: 0...min(10, clip.duration), using: &random)
            properties.enabled = Bool.random(using: &random)
            properties.opacity = Double.random(in: 0.2...1, using: &random)
            properties.volume = Double.random(in: -12...6, using: &random)
            if let result = try? project.applying(.setClip(id: clip.id, properties: properties)) { project = result.project }
        }
    }
    if project.duration > 4, let result = try? project.applying(.splitClips(atFrame: Int.random(in: 1..<project.duration, using: &random), ids: nil)) {
        project = result.project
    }
    if Int.random(in: 0..<3, using: &random) == 0 { project.videoTracks[1].hidden = true }
    if Int.random(in: 0..<3, using: &random) == 0 { project.audioTracks[1].muted = true }
    return project
}

@MainActor
private func runRoundTripTests() {
    var random = SeededRandom(2026)
    var problems: [String] = []
    var invalid: [String] = []
    var checkedClips = 0, checkedTransitions = 0, mergedPairs = 0
    for seed in 0..<150 {
        let project = randomProject(&random)
        guard project.duration > 0 else { continue }
        let output = FCPXMLWriter.write(project, options: .init(projectName: "Random \(seed)"))
        if let problem = validateFCPXML(output.xml) { invalid.append("#\(seed): \(problem)"); continue }
        guard let placed = placements(output.xml) else { problems.append("#\(seed): unreadable"); continue }
        let fps = project.settings.fps
        var remaining = placed.clips
        func take(_ wanted: Placed) -> Bool {
            guard let index = remaining.firstIndex(of: wanted) else { return false }
            remaining.remove(at: index)
            return true
        }
        // Every video clip is where it was, on its lane, with its source start;
        // sound travels inside it or as its own clip on its audio lane.
        var expectedAudio: [(Placed, String)] = []
        for (kind, tracks) in [(TrackKind.video, project.videoTracks), (.audio, project.audioTracks)] {
            for (index, track) in tracks.enumerated() {
                for clip in track.clips {
                    let media = project.media(clip.mediaID)!
                    let enabled = clip.enabled && !(kind == .video && track.hidden) && !(kind == .audio && track.muted)
                    let source = media.kind == .image ? ExactTime.zero : ExactTime(clip.sourceIn)
                    let lane = kind == .video ? index : -(index + 1)
                    let item = Placed(lane: lane, start: ExactTime(frames: clip.start, at: fps), duration: ExactTime(frames: clip.duration, at: fps),
                                      source: source, path: media.path, enabled: enabled, picture: kind == .video, sound: false)
                    if kind == .audio { expectedAudio.append((item, clip.id)); continue }
                    var withSound = item
                    withSound.sound = true
                    if take(item) || take(withSound) { checkedClips += 1 } else { problems.append("#\(seed): \(track.name) \(item) missing") }
                }
            }
        }
        for (item, _) in expectedAudio {
            var alone = item
            (alone.picture, alone.sound) = (false, true)
            if take(alone) { checkedClips += 1; continue }
            // Merged: a picture clip on a video lane at the same place carries it.
            let carried = placed.clips.contains { $0.lane >= 0 && $0.sound && $0.picture && $0.start == item.start && $0.duration == item.duration
                && $0.source == item.source && $0.path == item.path && $0.enabled == item.enabled }
            if carried { checkedClips += 1; mergedPairs += 1 } else { problems.append("#\(seed): audio \(item) missing") }
        }
        if !remaining.isEmpty { problems.append("#\(seed): extra \(remaining)") }
        // Every cross dissolve sits centred on its cut, on its track's lane
        // (or the merged picture lane, for sound carried inside picture).
        for (kind, tracks) in [(TrackKind.video, project.videoTracks), (.audio, project.audioTracks)] {
            for (index, track) in tracks.enumerated() {
                for transition in track.transitions where transition.kind == .crossDissolve {
                    guard let left = track.clips.first(where: { $0.id == transition.leftClip }) else { continue }
                    let start = ExactTime(frames: left.end - transition.framesBeforeCut, at: fps)
                    let duration = ExactTime(frames: transition.duration, at: fps)
                    let lane = kind == .video ? index : -(index + 1)
                    if placed.transitions.contains(where: { $0.lane == lane && $0.start == start && $0.duration == duration }) {
                        checkedTransitions += 1
                    } else if kind == .audio, placed.transitions.contains(where: { $0.lane >= 0 && $0.start == start && $0.duration == duration }) {
                        checkedTransitions += 1
                    } else {
                        problems.append("#\(seed): \(track.name) dissolve at \(start) missing")
                    }
                }
            }
        }
    }
    check("round trip: 150 random projects are valid FCPXML\(fcpxmlDTD == nil ? " (structure only, no DTD)" : " against the DTD")", invalid.isEmpty,
          invalid.prefix(3).joined(separator: "; "))
    check("round trip: every clip and dissolve lands on its exact frames, lane and source (\(checkedClips) clips, \(mergedPairs) merged sounds, \(checkedTransitions) dissolves)",
          problems.isEmpty && checkedClips > 500 && checkedTransitions > 20 && mergedPairs > 20, problems.prefix(4).joined(separator: "; "))
    // Deterministic: the same project writes the same bytes.
    check("round trip: output is deterministic", FCPXMLWriter.write(interchangeNTSCProject()).xml == FCPXMLWriter.write(interchangeNTSCProject()).xml)
}

// MARK: - Handoff files

@MainActor
private func runHandoffFileTests(_ fixtures: [String: Fixture], directory: URL) async {
    let folder = directory.appendingPathComponent("Handoff", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
        let red = try await ref(fixtures["red"]!), green = try await ref(fixtures["green"]!), tone = try await ref(fixtures["tone"]!)
        var project = testProject(media: [red, green, tone])
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, duration: 30))
        edit(&project, .insertClip(mediaID: "green", track: "V1", at: 30, sourceIn: RationalTime(seconds: 0.5), duration: 30))
        edit(&project, .insertClip(mediaID: "tone", track: "A2", at: 10, duration: 40))
        let projectFile = folder.appendingPathComponent("Cut.cve")
        let file = ProHandoff.defaultDestination(name: "Cut", projectFile: projectFile, folder: nil)
        check("handoff: the default file sits beside the project, named after it", file == folder.appendingPathComponent("Cut.fcpxml"))

        let result = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: file, collectMedia: false, overwrite: false)
        let xml = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("handoff: writes FCPXML pointing at the media where it is", xml.contains(red.url.absoluteString) && validateFCPXML(xml) == nil,
              validateFCPXML(xml) ?? "")
        check("handoff: probes the sound's channels and rate", xml.contains("audioChannels=\"") && xml.contains("audioRate=\"48000\""))
        check("handoff: nothing missing is reported for files on disk", !result.report.items(.dropped).contains { $0.message.contains("missing") })

        do {
            _ = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: file, collectMedia: false, overwrite: false)
            check("handoff: won't replace a file without overwrite", false)
        } catch { check("handoff: won't replace a file without overwrite", "\(error.localizedDescription)".contains("already exists")) }
        do {
            _ = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: red.url, collectMedia: false, overwrite: true)
            check("handoff: won't write over the media", false)
        } catch { check("handoff: won't write over the media", true) }
        do {
            _ = try await ProHandoff.export(testProject(), name: "Empty", projectFile: nil, to: folder.appendingPathComponent("Empty.fcpxml"), collectMedia: false, overwrite: true)
            check("handoff: refuses an empty timeline", false)
        } catch { check("handoff: refuses an empty timeline", true) }

        // Collecting: two files that share a name from different folders both arrive.
        let other = folder.appendingPathComponent("Elsewhere", isDirectory: true)
        try? FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let twin = other.appendingPathComponent("red.mov")
        try? FileManager.default.removeItem(at: twin)
        try FileManager.default.copyItem(at: fixtures["green"]!.url, to: twin)
        var twinRef = try await MediaLibrary.probe(twin)
        twinRef.id = "twin"
        project.media.append(twinRef)
        edit(&project, .insertClip(mediaID: "twin", track: "V2", at: 5, duration: 10))
        var progress: [Double] = []
        let collected = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: file, collectMedia: true, overwrite: true) { progress.append($0) }
        let mediaFolder = ProHandoff.mediaFolder(for: file)
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: mediaFolder.path)) ?? [])
        let collectedXML = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("handoff: collecting copies every file, renaming a clash", collected.mediaFolder == mediaFolder && collected.copied == 4
              && names == ["red.mov", "red 2.mov", "green.mov", "tone.wav"], "\(names) copied \(collected.copied)")
        check("handoff: the collected timeline points at the copies", collectedXML.contains(mediaFolder.appendingPathComponent("red%202.mov").lastPathComponent)
              && !collectedXML.contains(red.url.absoluteString) && collectedXML.contains("Cut%20Media/red.mov"))
        check("handoff: collecting reports progress to the end", progress.last == 1, "\(progress)")
        let again = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: file, collectMedia: true, overwrite: true)
        check("handoff: collecting again reuses the copies", again.copied == 0, "copied \(again.copied)")

        // A missing file is reported, and the timeline still references it.
        project.media.append(MediaRef(id: "gone", path: folder.appendingPathComponent("gone.mov").path, kind: .video, duration: 2,
                                      size: PixelSize(width: 640, height: 360), fps: 30))
        let missing = try await ProHandoff.export(project, name: "Cut", projectFile: projectFile, to: file, collectMedia: false, overwrite: true)
        check("handoff: missing media is reported as dropped", missing.report.items(.dropped).contains { $0.message.contains("1 media file missing") && $0.message.contains("gone.mov") })

        // Opening: Final Cut Pro takes the file; Resolve opens and the file shows; neither installed shows the file.
        let savedLocate = ProHandoff.locate
        defer { ProHandoff.locate = savedLocate }
        ProHandoff.locate = { id in id.hasPrefix("com.blackmagic-design") || id == "com.apple.FinalCut" ? URL(fileURLWithPath: "/Applications/Fake.app") : nil }
        check("handoff: Final Cut Pro is asked to open the file", ProHandoff.open(file, in: .finalCutPro) == .openedFile(.finalCutPro))
        check("handoff: Resolve is opened and the file shown (it can't take a file)", ProHandoff.open(file, in: .resolve) == .launchedApp(.resolve))
        ProHandoff.locate = { _ in nil }
        check("handoff: an app that isn't installed shows the file instead", ProHandoff.open(file, in: .resolve) == .notInstalled(.resolve))
        check("handoff: Resolve's next step names its import command", ProApp.resolve.nextStep(file: "Cut.fcpxml").contains("File ▸ Import ▸ Timeline"))
        check("handoff: app names parse", ProApp(name: "fcp") == .finalCutPro && ProApp(name: "DaVinci Resolve") == .resolve && ProApp(name: "premiere") == nil)

        // Reveal: the selection's media, else every clip's.
        let firstClip = project.videoTracks[0].clips[0].id
        check("handoff: reveal finds the selected clips' files", ProHandoff.mediaFiles(in: project, clips: [firstClip]) == [red.url])
        check("handoff: reveal with nothing selected finds every clip's files", Set(ProHandoff.mediaFiles(in: project, clips: [])) == Set([red.url, green.url, tone.url, twin]))
    } catch {
        check("handoff fixtures", false, "\(error)")
    }
}

// MARK: - Timecode probe

/// Writes a short movie whose timecode track starts at `frameNumber`.
private func writeTimecodeMovie(to url: URL, frameNumber: Int32, frameDuration: CMTime, quanta: UInt32) async throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
    var format: CMTimeCodeFormatDescription?
    CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32, frameDuration: frameDuration,
                                      frameQuanta: quanta, flags: 0, extensions: nil, formatDescriptionOut: &format)
    let timecode = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
    writer.add(video)
    writer.add(timecode)
    video.addTrackAssociation(withTrackOf: timecode, type: AVAssetTrack.AssociationType.timecode.rawValue)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<3 {
        while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        adaptor.append(buffer!, withPresentationTime: CMTimeMultiply(frameDuration, multiplier: Int32(frame)))
    }
    var bigEndian = frameNumber.bigEndian
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 4, blockAllocator: nil, customBlockSource: nil,
                                       offsetToData: 0, dataLength: 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    CMBlockBufferReplaceDataBytes(with: &bigEndian, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 4)
    var timing = CMSampleTimingInfo(duration: CMTimeMultiply(frameDuration, multiplier: 3), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var size = 4
    var sample: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                         sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                         sampleBufferOut: &sample)
    while !timecode.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
    timecode.append(sample!)
    video.markAsFinished()
    timecode.markAsFinished()
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

@MainActor
private func runTimecodeProbeTests(directory: URL) async {
    let url = directory.appendingPathComponent("timecode.mov")
    do {
        // 01:00:00;00 drop frame at 29.97 is frame 107892.
        try await writeTimecodeMovie(to: url, frameNumber: 107_892, frameDuration: CMTime(value: 1001, timescale: 30_000), quanta: 30)
        let start = await ProHandoff.timecodeStart(of: url)
        check("timecode: a camera file's start is read exactly", start.map(ExactTime.init) == ExactTime(interchangeCamTimecode), "\(String(describing: start))")
        let info = await ProHandoff.assetInfo(for: [MediaRef(id: "tc", path: url.path, kind: .video, duration: 0.1, size: PixelSize(width: 64, height: 64), fps: 29.97, hasAudio: false)])
        let project = Project(settings: Settings(fps: .fps29_97), media: [MediaRef(id: "tc", path: url.path, kind: .video, duration: 0.1, size: PixelSize(width: 64, height: 64), fps: 29.97, hasAudio: false)],
                              videoTracks: [Track(id: "V1", name: "V1", clips: [Clip(id: "c", mediaID: "tc", start: 0, duration: 2, sourceIn: RationalTime(value: 1001, timescale: 30_000))])],
                              audioTracks: [])
        let xml = FCPXMLWriter.write(project, options: .init(assets: info)).xml
        check("timecode: the asset starts there and the clip's source counts from it", xml.contains("start=\"107999892/30000s\" duration=")
              && xml.contains("name=\"timecode\" start=\"108000893/30000s\""), xml)
    } catch {
        check("timecode: fixture movie", false, "\(error)")
    }
}

// MARK: - Agent tool

@MainActor
private func runHandoffToolTests(_ fixtures: [String: Fixture], directory: URL) async {
    do {
        let red = try await ref(fixtures["red"]!), green = try await ref(fixtures["green"]!)
        var project = testProject(media: [red, green])
        let first = edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, duration: 30))!.created[0]
        edit(&project, .insertClip(mediaID: "green", track: "V1", at: 30, duration: 30))
        edit(&project, .setTrack(id: "V2", properties: TrackProperties(name: "Titles")))
        let folder = directory.appendingPathComponent("HandoffTool", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = EditorSession(project: project)
        defer { session.close() }
        let target = EditorToolTarget(session: session, workspace: folder)
        func call(_ input: [String: Any]) async -> (json: [String: Any], result: EditorToolResult) {
            let result = await EditorAgentTools.call("editor_handoff", input, target: target)
            return ((try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]) ?? [:], result)
        }
        check("editor_handoff: listed with the other tools", EditorAgentTools.names.contains("editor_handoff")
              && EditorAgentTools.mcpTools.contains { $0["name"] as? String == "editor_handoff" })

        let preview = await call(["action": "preview"])
        let previewReport = preview.json["report"] as? [String: Any]
        check("editor_handoff preview: returns the report without writing", (previewReport?["dropped"] as? [String])?.contains { $0.contains("“Titles”") } == true
              && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("Untitled Project.fcpxml").path), preview.result.text)

        let savedLocate = ProHandoff.locate
        defer { ProHandoff.locate = savedLocate }
        ProHandoff.locate = { $0.hasPrefix("com.blackmagic-design") ? URL(fileURLWithPath: "/Applications/Fake.app") : nil }
        let exported = await call(["app": "resolve", "path": "Out/cut"])
        check("editor_handoff: a missing folder is an error", exported.result.isError && exported.result.text.contains("doesn't exist"), exported.result.text)
        let done = await call(["app": "resolve", "path": "cut"])
        check("editor_handoff: writes <path>.fcpxml relative to the folder and opens Resolve", done.json["file"] as? String == "cut.fcpxml"
              && (done.json["handedOff"] as? String)?.contains("Opened DaVinci Resolve") == true
              && (done.json["nextStep"] as? String)?.contains("File ▸ Import ▸ Timeline") == true
              && FileManager.default.fileExists(atPath: folder.appendingPathComponent("cut.fcpxml").path), done.result.text)
        let twice = await call(["path": "cut.fcpxml"])
        check("editor_handoff: won't replace without overwrite, and says how", twice.result.isError && twice.result.text.contains("overwrite: true"), twice.result.text)
        let fcp = await call(["app": "finalCutPro", "path": "cut.fcpxml", "overwrite": true, "collectMedia": true])
        check("editor_handoff: Final Cut Pro not installed shows the file; collecting reports its folder", (fcp.json["handedOff"] as? String)?.contains("isn't installed") == true
              && fcp.json["mediaFolder"] as? String == "cut Media" && fcp.json["copied"] as? Int == 2, fcp.result.text)
        let wrong = await call(["path": "cut.mov"])
        check("editor_handoff: only .fcpxml paths", wrong.result.isError)
        let badApp = await call(["app": "premiere"])
        check("editor_handoff: an unknown app is refused with the valid ones", badApp.result.isError && badApp.result.text.contains("resolve, finalCutPro"))
        let reveal = await call(["action": "reveal", "clips": [first]])
        check("editor_handoff reveal: the clips' files", (reveal.json["revealed"] as? [String])?.count == 1, reveal.result.text)
        let unknown = await call(["action": "reveal", "clips": ["nope"]])
        check("editor_handoff reveal: unknown clip ids are refused", unknown.result.isError)
        check("editor_handoff: transcript labels", EditorAgentTools.label(tool: "editor_handoff", input: ["app": "resolve"]) == "Using Video Editor · open in DaVinci Resolve")
    } catch {
        check("editor_handoff fixtures", false, "\(error)")
    }
}

private let ntscXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>

<fcpxml version="1.10">
    <resources>
        <format id="r1" name="FFVideoFormat1080p2997" frameDuration="1001/30000s" width="1920" height="1080"/>
        <asset id="r2" name="C0001" start="107999892/30000s" duration="600600/30000s" hasVideo="1" format="r1" hasAudio="1" videoSources="1" audioSources="1" audioChannels="2" audioRate="48000">
            <media-rep kind="original-media" src="file:///Volumes/Shoot/Day%201/C0001.MP4"/>
        </asset>
        <format id="r3" name="FFVideoFormat3840x2160p5994" frameDuration="1001/60000s" width="3840" height="2160"/>
        <asset id="r4" name="Drone" start="0s" duration="300300/30000s" hasVideo="1" format="r3" videoSources="1">
            <media-rep kind="original-media" src="file:///Volumes/Shoot/Drone.mov"/>
        </asset>
        <effect id="r5" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
    </resources>
    <library>
        <event name="Catalog">
            <project name="Day 1">
                <sequence format="r1" duration="150150/30000s" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                    <spine>
                        <asset-clip ref="r2" offset="0s" name="C0001" start="108009902/30000s" duration="100100/30000s" srcEnable="video">
                            <adjust-blend amount="1">
                                <param name="amount">
                                    <keyframeAnimation>
                                        <keyframe time="108009902/30000s" value="1" curve="linear"/>
                                        <keyframe time="108099992/30000s" value="1" curve="linear"/>
                                        <keyframe time="108110002/30000s" value="0" curve="linear"/>
                                    </keyframeAnimation>
                                </param>
                            </adjust-blend>
                            <asset-clip ref="r4" lane="2" offset="108009902/30000s" name="Drone" start="0s" duration="30030/30000s" enabled="0"/>
                            <asset-clip ref="r2" lane="-1" offset="108009902/30000s" name="C0001" start="108009902/30000s" duration="120120/30000s" srcEnable="audio">
                                <adjust-volume amount="3dB"/>
                            </asset-clip>
                            <asset-clip ref="r2" lane="-2" offset="108019912/30000s" name="C0001" start="107999892/30000s" duration="30030/30000s" enabled="0" srcEnable="audio"/>
                            <spine lane="1" offset="108029922/30000s">
                                <asset-clip ref="r4" offset="0s" name="Drone" start="3003/30000s" duration="40040/30000s"/>
                                <transition name="Cross Dissolve" offset="35035/30000s" duration="10010/30000s">
                                    <filter-video ref="r5" name="Cross Dissolve"/>
                                </transition>
                                <asset-clip ref="r4" offset="40040/30000s" name="Drone" start="60060/30000s" duration="40040/30000s" enabled="0"/>
                            </spine>
                        </asset-clip>
                        <asset-clip ref="r2" offset="100100/30000s" name="C0001" start="108200092/30000s" duration="50050/30000s" srcEnable="video">
                            <adjust-crop mode="trim">
                                <trim-rect left="17.777778" top="0" right="17.777778" bottom="0"/>
                            </adjust-crop>
                            <adjust-blend amount="1">
                                <param name="amount">
                                    <keyframeAnimation>
                                        <keyframe time="108200092/30000s" value="0" curve="linear"/>
                                        <keyframe time="108210102/30000s" value="1" curve="linear"/>
                                        <keyframe time="108240132/30000s" value="1" curve="linear"/>
                                        <keyframe time="108250142/30000s" value="0" curve="linear"/>
                                    </keyframeAnimation>
                                </param>
                            </adjust-blend>
                        </asset-clip>
                    </spine>
                </sequence>
            </project>
        </event>
    </library>
</fcpxml>

"""

private let headXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>

<fcpxml version="1.10">
    <resources>
        <format id="r1" name="FFVideoFormat1080p2398" frameDuration="1001/24000s" width="1920" height="1080"/>
        <format id="r2" name="FFVideoFormat1080p25" frameDuration="1/25s" width="1920" height="1080"/>
        <asset id="r3" name="pal" start="0s" duration="4s" hasVideo="1" format="r2" videoSources="1">
            <media-rep kind="original-media" src="file:///Media/pal.mov"/>
        </asset>
        <asset id="r4" name="voice over" start="0s" duration="3s" hasAudio="1" audioSources="1">
            <media-rep kind="original-media" src="file:///Media/voice%20over.m4a"/>
        </asset>
        <effect id="r5" name="Cross Dissolve" uid="FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"/>
    </resources>
    <library>
        <event name="Catalog">
            <project name="Head">
                <sequence format="r1" duration="72072/24000s" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                    <spine>
                        <asset-clip ref="r3" offset="0s" name="pal" start="4800/24000s" duration="5005/24000s"/>
                        <transition name="Cross Dissolve" offset="0s" duration="10010/24000s">
                            <filter-video ref="r5" name="Cross Dissolve"/>
                        </transition>
                        <asset-clip ref="r3" offset="5005/24000s" name="pal" start="2s" duration="35035/24000s"/>
                        <gap name="Gap" offset="40040/24000s" start="40040/24000s" duration="32032/24000s">
                            <asset-clip ref="r4" lane="-1" offset="48048/24000s" name="voice over" start="0s" duration="24024/24000s">
                                <adjust-volume>
                                    <param name="amount">
                                        <fadeIn type="linear" duration="6006/24000s"/>
                                    </param>
                                </adjust-volume>
                            </asset-clip>
                        </gap>
                    </spine>
                </sequence>
            </project>
        </event>
    </library>
</fcpxml>

"""
