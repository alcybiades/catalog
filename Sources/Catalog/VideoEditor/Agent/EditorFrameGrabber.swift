import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// `editor_view`: composed frames as JPEGs, rendered through the same
/// composition and video composition as playback and export.
enum EditorFrameGrabber {
    static let defaultWidth = 640
    static let defaultTileWidth = 320

    @MainActor
    static func view(_ input: [String: Any], session: EditorSession) async throws -> EditorToolResult {
        let fps = session.project.settings.fps
        let count = (input["count"] as? NSNumber)?.intValue
        let from = try EditorAgentTools.frame(input["from"], key: "from", fps: fps)
        await session.waitForMedia()
        let project = session.project
        let built = session.composition
        let last = max(0, project.duration - 1)
        if let count {
            guard (2...16).contains(count) else { throw EditError("count must be 2…16 frames") }
            let start = max(0, from ?? 0)
            let end = try EditorAgentTools.frame(input["to"], key: "to", fps: fps) ?? last
            guard end >= start else { throw EditError("to (\(end)) must be at or after from (\(start))") }
            let frames = (0..<count).map { start + Int((Double(end - start) * Double($0) / Double(count - 1)).rounded()) }
            let width = clampWidth(input["width"], default: defaultTileWidth)
            let images = await render(built, frames: frames, width: width)
            guard let sheet = contactSheet(frames: frames, images: images, width: width, project: project),
                  let jpeg = jpeg(sheet) else { throw EditError("couldn't render the contact sheet") }
            let json = OrderedJSON.obj([
                ("frames", .array(frames.map { describe($0, project: project, built: built) })),
                ("image", .string("contact sheet, \(count) frames left to right, top to bottom, each labelled with frame and timecode")),
            ])
            return .json(json, summary: "Viewed \(count) frames", images: [jpeg])
        }
        guard input["to"] == nil, from == nil else { throw EditError("for a contact sheet pass count (2–16) with from/to; for one frame pass frame") }
        let frame = try EditorAgentTools.frame(input["frame"], key: "frame", fps: fps) ?? session.playhead
        guard frame >= 0 else { throw EditError("frame must be 0 or more") }
        let width = clampWidth(input["width"], default: defaultWidth)
        let image = await render(built, frames: [frame], width: width)[frame] ?? black(width: width, settings: project.settings)
        guard let jpeg = jpeg(image) else { throw EditError("couldn't encode the frame") }
        var info = describe(frame, project: project, built: built)
        if case .object(var pairs) = info {
            pairs.append(("image", .string("\(image.width)x\(image.height) JPEG of the composed output")))
            info = .object(pairs)
        }
        return .json(info, summary: "Viewed frame \(frame)", images: [jpeg])
    }

    private static func clampWidth(_ value: Any?, default: Int) -> Int {
        min(1920, max(160, (value as? NSNumber)?.intValue ?? `default`))
    }

    /// What is on screen at a frame: visible clips top layer first, and transitions.
    @MainActor
    static func describe(_ frame: Int, project: Project, built: BuiltComposition) -> OrderedJSON {
        let fps = project.settings.fps
        var layers: [OrderedJSON] = []
        var sound: [OrderedJSON] = []
        for address in project.clips(at: frame).reversed() {
            let track = project[track: address.track]
            let clip = project[clip: address]
            let media = project.media(clip.mediaID)
            let offset = frame - clip.start
            var entry: [(String, OrderedJSON?)] = [
                ("track", .string(track.name)), ("clip", .string(clip.id)), ("media", .string(media?.name ?? "?")),
                ("frameInClip", .int(offset)),
                ("sourceTime", .number(clip.sourceIn.seconds + fps.seconds(ofFrame: offset))),
            ]
            if !clip.enabled { entry.append(("disabled", .bool(true))) }
            if address.track.kind == .video && track.hidden { entry.append(("trackHidden", .bool(true))) }
            if address.track.kind == .audio && track.muted { entry.append(("trackMuted", .bool(true))) }
            if built.offlineClipIDs.contains(clip.id) { entry.append(("offline", .bool(true))) }
            if offset < clip.fadeIn { entry.append(("fadingIn", .string("\(offset + 1)/\(clip.fadeIn)"))) }
            if clip.end - frame <= clip.fadeOut { entry.append(("fadingOut", .string("\(clip.fadeOut - (clip.end - frame) + 1)/\(clip.fadeOut)"))) }
            if address.track.kind == .video { layers.append(.obj(entry)) } else { sound.append(.obj(entry)) }
        }
        var transitions: [OrderedJSON] = []
        for address in project.trackAddresses {
            let track = project[track: address]
            for transition in track.transitions {
                guard let range = project.range(of: transition), range.contains(frame) else { continue }
                transitions.append(.obj([("id", .string(transition.id)), ("track", .string(track.name)), ("kind", .string(transition.kind.rawValue)),
                                         ("progress", .number(Double(frame - range.lowerBound + 1) / Double(transition.duration), places: 2))]))
            }
        }
        return .obj([
            ("frame", .int(frame)), ("tc", .string(EditorAgentTools.tc(frame, fps))),
            ("pastEnd", frame >= project.duration ? .bool(true) : nil),
            ("video", .array(layers)),
            ("audio", sound.isEmpty ? nil : .array(sound)),
            ("transitions", transitions.isEmpty ? nil : .array(transitions)),
        ])
    }

    /// Composed frames, exact (zero tolerance), at most `width` pixels wide.
    /// Frames with no picture (past the end, or an empty timeline) are black.
    static func render(_ built: BuiltComposition, frames: [Int], width: Int) async -> [Int: CGImage] {
        let settings = built.project.settings
        let height = max(2, Int((Double(width) * Double(settings.height) / Double(settings.width)).rounded()))
        guard let videoComposition = built.videoComposition, built.duration > .zero else {
            return Dictionary(frames.map { ($0, black(width: width, settings: settings)) }, uniquingKeysWith: { a, _ in a })
        }
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: width, height: height)
        var images: [Int: CGImage] = [:]
        for frame in frames where images[frame] == nil {
            let time = settings.fps.time(ofFrame: frame)
            if CMTimeCompare(time, built.duration) < 0, let image = try? await generator.image(at: time).image {
                images[frame] = image
            } else {
                images[frame] = black(width: width, settings: settings)
            }
        }
        return images
    }

    static func black(width: Int, settings: Settings) -> CGImage {
        let height = max(2, Int((Double(width) * Double(settings.height) / Double(settings.width)).rounded()))
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// Tiles with a caption strip under each: "frame 120 · 00:00:04:00".
    @MainActor
    static func contactSheet(frames: [Int], images: [Int: CGImage], width: Int, project: Project) -> CGImage? {
        let settings = project.settings
        let tileHeight = max(2, Int((Double(width) * Double(settings.height) / Double(settings.width)).rounded()))
        let caption = 22, gap = 4
        let columns = frames.count <= 4 ? frames.count : Int(Double(frames.count).squareRoot().rounded(.up))
        let rows = (frames.count + columns - 1) / columns
        let sheetWidth = columns * width + (columns + 1) * gap
        let sheetHeight = rows * (tileHeight + caption) + (rows + 1) * gap
        guard let context = CGContext(data: nil, width: sheetWidth, height: sheetHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0.18, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: sheetWidth, height: sheetHeight))
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        defer { NSGraphicsContext.restoreGraphicsState() }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                                                         .foregroundColor: NSColor.white]
        for (index, frame) in frames.enumerated() {
            let column = index % columns, row = index / columns
            let x = gap + column * (width + gap)
            // CG's origin is bottom-left: row 0 is at the top.
            let top = sheetHeight - gap - row * (tileHeight + caption + gap)
            let imageRect = CGRect(x: x, y: top - tileHeight, width: width, height: tileHeight)
            if let image = images[frame] { context.draw(image, in: imageRect) }
            let text = "frame \(frame) · \(EditorAgentTools.tc(frame, settings.fps))" as NSString
            text.draw(at: NSPoint(x: CGFloat(x) + 4, y: imageRect.minY - CGFloat(caption) + 4), withAttributes: attributes)
        }
        return context.makeImage()
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
