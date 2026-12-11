import AppKit
import SceneKit
import simd
import ImageIO
import UniformTypeIdentifiers

_ = NSApplication.shared
var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}
@discardableResult
func waitFor(_ name: String, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(15)
    while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    if !condition() { check(name + " completed before timeout", false) }
    return condition()
}
func cgImage(_ image: NSImage?) -> CGImage? { image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("write-images-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: fixture) }
let original = fixture.appendingPathComponent("Original.png")
let cache = fixture.appendingPathComponent("cache")
func writeFixture(_ url: URL, red: CGFloat, orientation: Int = 1) {
    autoreleasepool {
        let context = CGContext(data: nil, width: 4000, height: 3000, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: red, green: 0.2, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4000, height: 3000))
        context.setFillColor(CGColor(red: 0.1, green: 0.9, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 1800, y: 600, width: 1000, height: 1200))
        let type = url.pathExtension == "jpg" ? UTType.jpeg : .png
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
    }
}
writeFixture(original, red: 0.8)
let originalBytes = try Data(contentsOf: original)
let loader = ImageLoader(cacheDirectory: cache, memoryLimit: 1024 * 1024, diskLimit: 1024 * 1024)
check("retina thumbnail size is display-sized", ImageLoader.thumbnailPixels(points: 160, scale: 2) == 384)
var thumbnail: CGImage?
var loaded = false
let first = loader.thumbnail(original, pixels: 384) {
    check("thumbnail delivery is on main for view updates", Thread.isMainThread)
    thumbnail = $0; loaded = true
}
var duplicateLoaded = false
loader.thumbnail(original, pixels: 384) { duplicateLoaded = $0 != nil }
check("identical visible requests share one flight", loader.pendingThumbnailCount == 1)
waitFor("thumbnail", { loaded && duplicateLoaded })
check("thumbnail is bounded and keeps aspect ratio", thumbnail?.width == 384 && thumbnail?.height == 288)
check("duplicate requests decode source once", loader.statistics.thumbnailDecodes == 1)
let thumbCost = thumbnail.map { $0.bytesPerRow * $0.height } ?? 0
check("cache accounts for actual decoded bytes", loader.cachedThumbnailBytes == thumbCost)
loaded = false
loader.thumbnail(original, pixels: 384) { loaded = $0 != nil }
waitFor("memory hit", { loaded })
check("repeat scrolling uses decoded memory cache", loader.statistics.memoryHits == 1)
let warmLoader = ImageLoader(cacheDirectory: cache)
loaded = false
warmLoader.thumbnail(original, pixels: 384) { loaded = $0 != nil }
waitFor("disk hit", { loaded })
check("relaunch uses cached thumbnail without source decode", warmLoader.statistics.diskHits == 1 && warmLoader.statistics.thumbnailDecodes == 0)

var full: NSImage?
var fullLoaded = false
loader.original(original) { full = $0; fullLoaded = true }
waitFor("original", { fullLoaded })
let fullCG = cgImage(full)
check("viewer loads original native resolution above old 2800 cap", fullCG?.width == 4000 && fullCG?.height == 3000)
check("original does not enter thumbnail cache", loader.cachedThumbnailBytes == thumbCost)
func pixel(_ image: CGImage?, x: Int, y: Int) -> [UInt8] {
    guard let crop = image?.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return [] }
    let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: 4))
}
autoreleasepool {
    let source = CGImageSourceCreateWithURL(original as CFURL, nil)!
    let originalCG = CGImageSourceCreateImageAtIndex(source, 0, nil)
    check("original preview preserves source pixels", pixel(fullCG, x: 100, y: 100) == pixel(originalCG, x: 100, y: 100) && pixel(fullCG, x: 2200, y: 1800) == pixel(originalCG, x: 2200, y: 1800))
}
print("DECODED BYTES: thumbnail=\(thumbCost), original=\(fullCG.map { $0.bytesPerRow * $0.height } ?? 0)")
full = nil
check("source file remains untouched", try Data(contentsOf: original) == originalBytes)

let rotated = fixture.appendingPathComponent("Portrait.jpg")
writeFixture(rotated, red: 0.8, orientation: 6)
loaded = false
loader.original(rotated) { image in
    check("original preserves native dimensions with EXIF rotation", cgImage(image)?.width == 3000 && cgImage(image)?.height == 4000)
    loaded = true
}
waitFor("oriented original", { loaded })
loaded = false
loader.thumbnail(rotated, pixels: 384) { image in
    check("thumbnail also applies EXIF rotation", image?.width == 288 && image?.height == 384)
    loaded = true
}
waitFor("oriented thumbnail", { loaded })

let changed = fixture.appendingPathComponent("Changed.png")
try FileManager.default.copyItem(at: original, to: changed)
var cancelledCallback = false
let cancelled = loader.thumbnail(changed, pixels: 384) { _ in cancelledCallback = true }
loaded = false
loader.thumbnail(changed, pixels: 384) { loaded = $0 != nil }
cancelled.cancel()
waitFor("remaining subscriber", { loaded })
check("cancelling one subscriber preserves another", !cancelledCallback)
let decodesBefore = loader.statistics.thumbnailDecodes
writeFixture(changed, red: 0.3)
try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: changed.path)
loaded = false
loader.thumbnail(changed, pixels: 384) { loaded = $0 != nil }
waitFor("modified image", { loaded })
check("editing source invalidates thumbnail caches", loader.statistics.thumbnailDecodes == decodesBefore + 1)

// Exercise an eviction budget and a burst of offscreen requests against many
// original files, without keeping their decoded pixels in the test fixture.
var files: [URL] = []
for index in 0..<120 {
    let url = fixture.appendingPathComponent("Image-\(index).png")
    try FileManager.default.copyItem(at: original, to: url); files.append(url)
}
var completed = 0
let begin = Date()
for url in files.prefix(12) { loader.thumbnail(url, pixels: 384) { _ in completed += 1 } }
waitFor("cache eviction batch", { completed == 12 })
check("decoded thumbnail cache stays inside budget", loader.cachedThumbnailBytes <= 1024 * 1024)
let cacheFiles = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.fileSizeKey])
let diskBytes = cacheFiles.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
check("disk thumbnail cache stays inside budget", diskBytes <= 1024 * 1024)
var offscreenCallbacks = 0
for url in files {
    let request = loader.thumbnail(url, pixels: 384) { _ in offscreenCallbacks += 1 }
    request.cancel()
}
check("offscreen cancellation clears pending requests immediately", loader.pendingThumbnailCount == 0)
RunLoop.current.run(until: Date().addingTimeInterval(0.2))
check("cancelled cells never receive late images", offscreenCallbacks == 0)
print(String(format: "12 original-to-thumbnail decodes: %.3fs; cached thumbnail bytes: %d", Date().timeIntervalSince(begin), loader.cachedThumbnailBytes))
check("original request cancellation is supported", { let request = loader.original(original) { _ in check("cancelled original callback suppressed", false) }; request.cancel(); return request.isCancelled }())
RunLoop.current.run(until: Date().addingTimeInterval(0.2))

// PDFs: the first page, through the same cached, cancellable pipeline.
/// Writes a PDF of `pages` US Letter pages; page 1 is red at the top.
func writePDF(_ url: URL, pages: Int, rotate: Int = 0, password: String? = nil) {
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    var info: [CFString: Any] = [:]
    if let password { info[kCGPDFContextUserPassword] = password; info[kCGPDFContextOwnerPassword] = password }
    let context = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary)!
    for index in 0..<pages {
        let pageInfo: [CFString: Any] = rotate != 0 ? ["Rotate" as CFString: rotate] : [:]
        context.beginPDFPage(pageInfo as CFDictionary)
        context.setFillColor(CGColor(red: index == 0 ? 0.9 : 0.1, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 692, width: 612, height: 100))
        context.endPDFPage()
    }
    context.closePDF()
}
let pdf = fixture.appendingPathComponent("Paper.pdf")
writePDF(pdf, pages: 3)
check("PDFs are recognised by extension, any case", PDFThumbnail.isPDF(pdf) && PDFThumbnail.isPDF(URL(fileURLWithPath: "/x/A.PDF"))
      && !PDFThumbnail.isPDF(original))
check("PDF page count", PDFThumbnail.pageCount(pdf) == 3)
var pdfThumb: CGImage?
loaded = false
let decodesBeforePDF = loader.statistics.thumbnailDecodes
loader.thumbnail(pdf, pixels: 384) { pdfThumb = $0; loaded = true }
waitFor("PDF thumbnail", { loaded })
check("PDF thumbnail is the page's shape, longer side bounded", pdfThumb?.height == 384 && pdfThumb?.width == 297)
check("PDF thumbnail decodes once through the loader", loader.statistics.thumbnailDecodes == decodesBeforePDF + 1)
func pdfPixel(_ image: CGImage?, x: Int, y: Int) -> (r: Int, g: Int, b: Int)? {
    guard let image, let data = NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
    return (Int(data.redComponent * 255), Int(data.greenComponent * 255), Int(data.blueComponent * 255))
}
let top = pdfPixel(pdfThumb, x: 150, y: 20), bottom = pdfPixel(pdfThumb, x: 150, y: 300)
check("PDF thumbnail draws the first page upright", (top?.r ?? 0) > 180 && (top?.g ?? 255) < 80)
check("PDF thumbnail fills transparent pages with white", (bottom?.r ?? 0) > 240 && (bottom?.g ?? 0) > 240 && (bottom?.b ?? 0) > 240)
loaded = false
loader.thumbnail(pdf, pixels: 384) { loaded = $0 != nil }
waitFor("PDF memory hit", { loaded })
check("PDF thumbnails come from the cache the second time", loader.statistics.thumbnailDecodes == decodesBeforePDF + 1)
var cancelledPDF = false
loader.thumbnail(pdf, pixels: 512) { _ in cancelledPDF = true }.cancel()
RunLoop.current.run(until: Date().addingTimeInterval(0.2))
check("cancelled PDF thumbnails never deliver", !cancelledPDF)

let landscape = fixture.appendingPathComponent("Rotated.pdf")
writePDF(landscape, pages: 1, rotate: 90)
let rotatedPage = PDFThumbnail.render(landscape, pixels: 400)
check("a rotated page renders turned", rotatedPage?.width == 400 && rotatedPage?.height == 309)

let corrupt = fixture.appendingPathComponent("Broken.pdf")
try Data("%PDF-1.7 this is not really a PDF".utf8).write(to: corrupt)
loaded = false
var corruptThumb: CGImage? = CGImage?.none
loader.thumbnail(corrupt, pixels: 256) { corruptThumb = $0; loaded = true }
waitFor("corrupt PDF thumbnail", { loaded })
check("a corrupt PDF has no thumbnail and no page count", corruptThumb == nil && PDFThumbnail.pageCount(corrupt) == nil)

let locked = fixture.appendingPathComponent("Locked.pdf")
writePDF(locked, pages: 2, password: "secret")
check("a password-locked PDF has no thumbnail and no page count",
      PDFThumbnail.render(locked, pixels: 256) == nil && PDFThumbnail.pageCount(locked) == nil)

// Video and audio: poster frames and waveforms through the same pipeline.
let movie = fixture.appendingPathComponent("Clip.mov")
check("fixture movie is written", writeFixtureMovie(movie, seconds: 4, blackUntil: 0.8))
func media(_ name: String) -> URL { URL(fileURLWithPath: "/x/\(name)") }
check("movies AVFoundation opens are video", ["a.mov", "b.mp4", "c.m4v", "D.MOV", "e.3gp", "f.mts"].allSatisfy { MediaThumbnail.isVideo(media($0)) })
check("sound files are audio, not video", ["a.m4a", "b.mp3", "c.wav", "d.aiff", "e.caf"].allSatisfy { MediaThumbnail.isAudio(media($0)) && !MediaThumbnail.isVideo(media($0)) })
check("movies AVFoundation can't open, images and PDFs aren't media",
      ["a.webm", "b.mkv", "c.png", "d.pdf", "e", "f.txt"].allSatisfy { !MediaThumbnail.isMedia(media($0)) })
check("posters sample a little way in, then further", MediaThumbnail.posterTimes(duration: 4) == [0.5, 1.6]
      && MediaThumbnail.posterTimes(duration: 100) == [3, 20] && MediaThumbnail.posterTimes(duration: 0.6) == [0.3]
      && MediaThumbnail.posterTimes(duration: 0) == [0] && MediaThumbnail.posterTimes(duration: .nan) == [0])
check("durations format as m:ss and h:mm:ss", MediaThumbnail.format(0) == "0:00" && MediaThumbnail.format(7.4) == "0:07"
      && MediaThumbnail.format(245) == "4:05" && MediaThumbnail.format(3723) == "1:02:03" && MediaThumbnail.format(59.6) == "1:00"
      && MediaThumbnail.format(59.6, rounding: .down) == "0:59" && MediaThumbnail.format(.nan) == "0:00" && MediaThumbnail.format(-3) == "0:00")

var poster: CGImage?
loaded = false
let decodesBeforeVideo = loader.statistics.thumbnailDecodes
loader.thumbnail(movie, pixels: 256) { poster = $0; loaded = true }
waitFor("video poster", { loaded })
check("a video's poster keeps its shape, longer side bounded", poster?.width == 256 && poster?.height == 192)
let posterColor = pdfPixel(poster, x: 40, y: 96)
check("the poster skips the black opening for a real frame", (posterColor?.r ?? 0) > 150 && (posterColor?.g ?? 255) < 120
      && poster.map(MediaThumbnail.brightness) ?? 0 > 0.08)
check("a poster decodes once through the loader", loader.statistics.thumbnailDecodes == decodesBeforeVideo + 1)
loaded = false
loader.thumbnail(movie, pixels: 256) { loaded = $0 != nil }
waitFor("video poster memory hit", { loaded })
check("posters come from the cache the second time", loader.statistics.thumbnailDecodes == decodesBeforeVideo + 1)
var cancelledVideo = false
loader.thumbnail(movie, pixels: 512) { _ in cancelledVideo = true }.cancel()
RunLoop.current.run(until: Date().addingTimeInterval(0.3))
check("cancelled posters never deliver", !cancelledVideo)

let portrait = fixture.appendingPathComponent("Phone.mp4")
check("fixture sideways movie is written", writeFixtureMovie(portrait, seconds: 2, transform: CGAffineTransform(rotationAngle: .pi / 2)))
loaded = false
var portraitPoster: CGImage?
loader.thumbnail(portrait, pixels: 256) { portraitPoster = $0; loaded = true }
waitFor("sideways poster", { loaded })
check("phone footage's poster is turned upright", portraitPoster?.width == 192 && portraitPoster?.height == 256)

let tone = fixture.appendingPathComponent("Tone.wav")
check("fixture tone is written", writeFixtureTone(tone, seconds: 2))
loaded = false
var wave: CGImage?
loader.thumbnail(tone, pixels: 256) { wave = $0; loaded = true }
waitFor("audio waveform thumbnail", { loaded })
check("audio gets a waveform tile", wave?.width == 256 && wave?.height == 192)
var peaks: [Float]?
var durations: (movie: Double?, tone: Double?)
loaded = false
DispatchQueue.global().async {
    let found = MediaWaveform.peaks(tone, count: 10)
    let lengths = (MediaThumbnail.duration(movie), MediaThumbnail.duration(tone))
    DispatchQueue.main.async { peaks = found; durations = lengths; loaded = true }
}
waitFor("waveform peaks", { loaded })
check("waveform peaks follow the swell, loudest scaled to 1", peaks?.count == 10 && (peaks?.last ?? 0) > 0.9
      && (peaks?.first ?? 1) < 0.2 && peaks == peaks?.sorted())
check("durations are read from the files", abs((durations.movie ?? 0) - 4) < 0.05 && abs((durations.tone ?? 0) - 2) < 0.05)
var mainDuration: Double?
MediaThumbnail.loadDuration(movie) { mainDuration = $0 }
waitFor("duration on the main thread", { mainDuration != nil })
check("loadDuration delivers on the main thread", abs((mainDuration ?? 0) - 4) < 0.05)

let brokenMovie = fixture.appendingPathComponent("Broken.mov")
try Data("not really a movie".utf8).write(to: brokenMovie)
loaded = false
var brokenPoster: CGImage? = CGImage?.none
loader.thumbnail(brokenMovie, pixels: 256) { brokenPoster = $0; loaded = true }
waitFor("broken movie thumbnail", { loaded })
check("a damaged movie has no poster", brokenPoster == nil)

// 3D models: fixtures written as text (or built in memory), never committed.
let models = fixture.appendingPathComponent("Models")
try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
let torus = ModelFixtures.torusOBJ(in: models)
let bare = ModelFixtures.torusOBJ(in: models, name: "Bare", material: false)
let cube = ModelFixtures.cubeOBJ(in: models)
let wedge = ModelFixtures.wedgeSTL(in: models)
let tetra = ModelFixtures.tetraPLY(in: models)
let colored = ModelFixtures.tetraPLY(in: models, name: "Colored", colored: true)
let pyramid = ModelFixtures.pyramidGLTF(in: models)
let pyramidGLB = ModelFixtures.pyramidGLTF(in: models, name: "PyramidB", glb: true)

check("models: formats by extension, any case", ModelFormat(url: URL(fileURLWithPath: "/x/a.OBJ")) == .obj
      && ModelFormat(url: URL(fileURLWithPath: "/x/a.usdz")) == .usd && ModelFormat(url: URL(fileURLWithPath: "/x/a.usda")) == .usd
      && ModelFormat(url: URL(fileURLWithPath: "/x/a.glb")) == .gltf && ModelFormat(url: URL(fileURLWithPath: "/x/a.abc")) == .abc
      && ModelFormat(url: URL(fileURLWithPath: "/x/a.blend")) == .blend && ModelFormat(url: URL(fileURLWithPath: "/x/a.fbx")) == .fbx
      && ModelFormat(url: original) == nil && ModelFormat(url: pdf) == nil)
check("models: Blender and FBX aren't thumbnailed directly", !ModelFile.isThumbnailable(URL(fileURLWithPath: "/x/a.blend"))
      && !ModelFile.isThumbnailable(URL(fileURLWithPath: "/x/a.fbx")) && ModelFile.isThumbnailable(torus) && ModelThumbnail.handles(pyramidGLB))

func loadModel(_ url: URL) -> LoadedModel? {
    do { return try ModelLoader.load(url) } catch { print("  load \(url.lastPathComponent): \(error)"); return nil }
}
let torusModel = loadModel(torus)
check("OBJ: a torus's triangles (48 × 20 quads, split)", torusModel?.triangleCount == 1920 && (torusModel?.vertexCount ?? 0) > 0)
check("OBJ: its material library and texture are found and watched",
      torusModel?.dependencies.map(\.lastPathComponent) == ["Torus.mtl", "Torus-checker.png"] && torusModel?.usesClay == false)
var torusTextured = false, torusNormals = true
torusModel?.content.enumerateHierarchy { node, _ in
    guard let geometry = node.geometry else { return }
    if geometry.materials.contains(where: { $0.diffuse.contents != nil && !($0.diffuse.contents is NSColor) }) { torusTextured = true }
    if geometry.sources(for: .normal).isEmpty { torusNormals = false }
}
check("OBJ: the texture resolves relative to the file", torusTextured)
check("OBJ: missing normals are generated", torusNormals)
check("OBJ without a material library wears clay", loadModel(bare)?.usesClay == true)
let cubeModel = loadModel(cube)
check("OBJ: a cube is 12 triangles with its own material", cubeModel?.triangleCount == 12 && cubeModel?.usesClay == false)
let wedgeModel = loadModel(wedge)
check("STL: ASCII loads, 8 triangles, in clay", wedgeModel?.triangleCount == 8 && wedgeModel?.usesClay == true)
check("PLY: ASCII loads, 4 triangles, bare ones in clay", loadModel(tetra).map { $0.triangleCount == 4 && $0.usesClay } == true)
check("PLY: vertex colours keep their colours", loadModel(colored)?.usesClay == false)
let pyramidModel = loadModel(pyramid), glbModel = loadModel(pyramidGLB)
check("glTF: indexed mesh under a node, flat normals made (6 triangles, 18 corners)",
      pyramidModel?.triangleCount == 6 && pyramidModel?.vertexCount == 18 && pyramidModel?.usesClay == false)
check("GLB: the same mesh from the binary container", glbModel?.triangleCount == 6 && glbModel?.vertexCount == 18)
var glbTexture: Any?
glbModel?.content.enumerateHierarchy { node, _ in if let contents = node.geometry?.materials.first?.diffuse.contents { glbTexture = contents } }
check("GLB: the base colour texture comes from a buffer view", glbTexture.map { CFGetTypeID($0 as CFTypeRef) == CGImage.typeID } == true)
if let pyramidModel {
    let stage = ModelStage(model: pyramidModel, style: .thumbnail)
    // The node lifts the mesh by 1, but the stage sets it on the ground.
    check("glTF: node transforms apply, and the stage grounds and centres the model",
          abs(stage.size.y - 1.5) < 1e-4 && abs(stage.bounds.min.y) < 1e-4 && abs(stage.bounds.min.x + 1) < 1e-4)
}

// Errors: empty, damaged, unsupported, Blender.
let empty = models.appendingPathComponent("Empty.obj")
FileManager.default.createFile(atPath: empty.path, contents: Data())
let junk = models.appendingPathComponent("Junk.stl")
try Data((0..<300).map { UInt8($0 % 251) }).write(to: junk)
let fbx = models.appendingPathComponent("Rig.fbx")
try Data("Kaydara FBX Binary".utf8).write(to: fbx)
let blend = models.appendingPathComponent("Scene.blend")
try Data("BLENDER-v300".utf8).write(to: blend)
func loadError(_ url: URL) -> ModelError? { do { _ = try ModelLoader.load(url); return nil } catch { return error as? ModelError } }
check("an empty model file is an error", loadError(empty) == .empty)
if case .unreadable = loadError(junk) { check("a damaged STL is unreadable", true) } else { check("a damaged STL is unreadable", false) }
if case .unsupported = loadError(fbx) { check("FBX says it can't be previewed", true) } else { check("FBX says it can't be previewed", false) }
check("a .blend needs Blender to load", loadError(blend) == .needsBlender)
let gltfFile = models.appendingPathComponent("Draco.gltf")
try #"{"asset":{"version":"2.0"},"extensionsRequired":["KHR_draco_mesh_compression"]}"#.write(to: gltfFile, atomically: true, encoding: .utf8)
if case .unsupported(let why) = loadError(gltfFile) { check("glTF names an extension it can't read", why.contains("draco")) }
else { check("glTF names an extension it can't read", false) }

// Z-up: STL stands up by default; Y-up formats don't turn.
if let wedgeModel {
    let stage = ModelStage(model: wedgeModel, style: .thumbnail)
    check("Z-up: an STL's Z (3 tall) becomes up", stage.zUp && abs(stage.size.y - 3) < 1e-3 && abs(stage.size.z - 1) < 1e-3)
    stage.setZUp(false)
    check("Z-up: flipping back shows the file's own Y up", abs(stage.size.y - 1) < 1e-3 && abs(stage.size.z - 3) < 1e-3
          && abs(stage.bounds.min.y) < 1e-4)
}
if let cubeModel { check("Z-up: OBJ is Y-up by default", !ModelStage(model: cubeModel, style: .viewer).zUp) }

// Framing math.
check("framing: a unit sphere at 30° fills the view from ~3.86 (with no margin)",
      abs(ModelFraming.distance(radius: 1, fieldOfView: 30, aspect: 1, margin: 1) - 1 / sin(Float.pi / 12)) < 1e-4)
check("framing: a narrow view backs off further", ModelFraming.distance(radius: 1, aspect: 0.5) > ModelFraming.distance(radius: 1, aspect: 2))
for scale: Float in [0.001, 1, 5000] {
    let low = SIMD3<Float>(-1, 0, -2) * scale, high = SIMD3<Float>(1, 3, 2) * scale
    let orbit = ModelFraming.frame(min: low, max: high, aspect: 1.5)
    let planes = ModelFraming.clipPlanes(distance: orbit.distance, radius: simd_length(high - low) / 2)
    // Every corner is in front of the near plane and before the far one, and inside the view.
    let back = orbit.direction, right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back)), up = simd_cross(back, right)
    let tanV = tan(ModelFraming.fieldOfView * .pi / 360), tanH = tanV * 1.5
    var fits = true
    for corner in 0..<8 {
        let point = SIMD3<Float>(corner & 1 == 0 ? low.x : high.x, corner & 2 == 0 ? low.y : high.y, corner & 4 == 0 ? low.z : high.z)
        let relative = point - orbit.position
        let depth = -simd_dot(relative, back)
        if depth < planes.near || depth > planes.far { fits = false }
        if abs(simd_dot(relative, right)) > depth * tanH * 1.001 || abs(simd_dot(relative, up)) > depth * tanV * 1.001 { fits = false }
    }
    let offset = simd_length(orbit.target - (low + high) / 2)
    let centred = offset < 1e-3 * scale
    let sane = planes.near > 0 && planes.far / planes.near < 1e5
    check("framing: a model \(scale)× the size is centred, in view and between the clip planes", fits && centred && sane)
}
check("framing: grid steps are 1, 2 or 5 × a power of ten", ModelFraming.gridStep(radius: 4) == 1 && ModelFraming.gridStep(radius: 9) == 2
      && abs(ModelFraming.gridStep(radius: 0.03) - 0.005) < 1e-6)

// Thumbnails, through the loader's cached, cancellable pipeline.
func isBlank(_ image: CGImage?) -> Bool {
    guard let image else { return true }
    let rep = NSBitmapImageRep(cgImage: image)
    var lowest: CGFloat = 1, highest: CGFloat = 0
    for y in stride(from: 0, to: image.height, by: max(1, image.height / 32)) {
        for x in stride(from: 0, to: image.width, by: max(1, image.width / 32)) {
            guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            lowest = min(lowest, color.brightnessComponent); highest = max(highest, color.brightnessComponent)
        }
    }
    return highest - lowest < 0.15
}
func saturation(_ image: CGImage?) -> Int {
    guard let image else { return 0 }
    let rep = NSBitmapImageRep(cgImage: image)
    var count = 0
    for y in stride(from: 0, to: image.height, by: 8) {
        for x in stride(from: 0, to: image.width, by: 8) where (rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.saturationComponent ?? 0) > 0.4 { count += 1 }
    }
    return count
}
var modelThumb: CGImage?
loaded = false
let decodesBeforeModel = loader.statistics.thumbnailDecodes
loader.thumbnail(torus, pixels: 256) { modelThumb = $0; loaded = true }
waitFor("model thumbnail", { loaded })
check("model thumbnail: square, at the size asked for", modelThumb?.width == 256 && modelThumb?.height == 256)
check("model thumbnail: not a blank image", !isBlank(modelThumb))
check("model thumbnail: the checker texture shows", saturation(modelThumb) > 20)
check("model thumbnail: decoded once through the loader", loader.statistics.thumbnailDecodes == decodesBeforeModel + 1)
loaded = false
loader.thumbnail(torus, pixels: 256) { loaded = $0 != nil }
waitFor("model memory hit", { loaded })
check("model thumbnails come from the cache the second time", loader.statistics.thumbnailDecodes == decodesBeforeModel + 1)
var cancelledModel = false
loader.thumbnail(wedge, pixels: 384) { _ in cancelledModel = true }.cancel()
RunLoop.current.run(until: Date().addingTimeInterval(0.3))
check("cancelled model thumbnails never deliver", !cancelledModel)
for url in [bare, wedge, tetra, pyramid, pyramidGLB] {
    var image: CGImage?
    loaded = false
    loader.thumbnail(url, pixels: 128) { image = $0; loaded = true }
    waitFor("\(url.lastPathComponent) thumbnail", { loaded })
    check("model thumbnail: \(url.lastPathComponent) renders", image != nil && !isBlank(image))
}
var failedModel: CGImage? = CGImage?.none
loaded = false
loader.thumbnail(junk, pixels: 128) { failedModel = $0; loaded = true }
waitFor("damaged model thumbnail", { loaded })
check("a damaged model has no thumbnail", failedModel == nil)

// Word and Pages documents: Quick Look's first page (or a Pages file's
// embedded preview), through the same cached pipeline.
let documents = fixture.appendingPathComponent("Documents")
try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
let report = DocumentFixtures.docx(at: documents.appendingPathComponent("Report.docx"))
let garden = DocumentFixtures.pagesWithPreviewImage(at: documents.appendingPathComponent("Garden.pages"))
let recipes = DocumentFixtures.pagesPackageWithPreviewPDF(at: documents.appendingPathComponent("Recipes.pages"))
let brokenDocument = DocumentFixtures.corrupt(at: documents.appendingPathComponent("Broken.docx"))
check("documents go through the document thumbnailer", DocumentThumbnail.handles(report) && DocumentThumbnail.handles(recipes)
      && !DocumentThumbnail.handles(pdf) && !ModelThumbnail.handles(report))
func documentThumbnail(_ url: URL, pixels: Int = 256) -> CGImage? {
    var image: CGImage?
    loaded = false
    loader.thumbnail(url, pixels: pixels) { image = $0; loaded = true }
    waitFor("\(url.lastPathComponent) thumbnail", { loaded })
    return image
}
let decodesBeforeDocument = loader.statistics.thumbnailDecodes
let reportThumb = documentThumbnail(report)
check("a .docx thumbnail is its first page: portrait, no larger than asked, not blank",
      reportThumb.map { $0.height == 256 && $0.width < $0.height } == true && !isBlank(reportThumb))
check("a .docx thumbnail shows its picture (the chart's colours)", saturation(reportThumb) > 3)
check("a .docx thumbnail sits on white", pdfPixel(reportThumb, x: 4, y: 128).map { $0.r > 240 && $0.g > 240 && $0.b > 240 } == true)
_ = documentThumbnail(report)
check("document thumbnails come from the cache the second time", loader.statistics.thumbnailDecodes == decodesBeforeDocument + 1)
let gardenThumb = documentThumbnail(garden)
check("a Pages file's thumbnail is its preview (green block)", gardenThumb != nil && saturation(gardenThumb) > 3)
var recipeThumb: CGImage?
loaded = false
DispatchQueue.global().async {
    let image = DocumentThumbnail.render(recipes, pixels: 200, timeout: 10)
    DispatchQueue.main.async { recipeThumb = image; loaded = true }
}
waitFor("Recipes.pages thumbnail", { loaded })
check("a Pages package's thumbnail is a page", recipeThumb.map { max($0.width, $0.height) == 200 } == true && !isBlank(recipeThumb))
check("a damaged document has no thumbnail", documentThumbnail(brokenDocument) == nil)

print(failures == 0 ? "ALL IMAGE TESTS PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
