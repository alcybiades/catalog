import Foundation
import CryptoKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

/// An image, video, audio file, PDF, 3D model or Word or Pages document the agent produced or pointed to, shown inline in
/// the transcript: a remote URL or a local file.
struct AgentMedia: Identifiable, Hashable {
    enum Kind: String, Hashable { case image, video, audio, pdf, model, document }
    var url: URL
    var kind: Kind
    var id: String { url.absoluteString }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    /// Voice takes, music and sound effects (whatever AVFoundation plays).
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "aifc", "flac", "caf", "ogg", "oga", "opus"]

    static func kind(ofExtension ext: String) -> Kind? {
        let ext = ext.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if ext == "pdf" { return .pdf }
        if ModelFile.isThumbnailable(URL(fileURLWithPath: "x." + ext)) { return .model }
        if DocumentFile.isDocument(URL(fileURLWithPath: "x." + ext)) { return .document }
        return nil
    }

    static func kind(ofMIME mime: String) -> Kind? {
        let mime = mime.lowercased()
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .audio }
        if mime == "application/pdf" || mime == "application/x-pdf" { return .pdf }
        if mime.hasPrefix("model/") { return .model }
        if mime == "application/vnd.openxmlformats-officedocument.wordprocessingml.document" || mime == "application/msword"
            || mime == "application/vnd.apple.pages" || mime == "application/x-iwork-pages-sffpages" { return .document }
        return nil
    }

    /// A URL (or path) whose extension names a media type.
    static func from(_ url: URL) -> AgentMedia? {
        kind(ofExtension: url.pathExtension).map { AgentMedia(url: url, kind: $0) }
    }
}

/// Finds media in what the agent says and in its tools' results.
enum AgentMediaParser {
    private static let markdownImage = try! NSRegularExpression(pattern: #"!\[[^\]\n]*\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)"#)
    private static let markdownLink = try! NSRegularExpression(pattern: #"(?<!!)\[[^\]\n]*\]\(\s*<?([^)\s>]+)>?\s*\)"#)
    private static let bareURL = try! NSRegularExpression(pattern: #"https?://[^\s<>()\[\]"'`]+"#)
    private static let localPath = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(`"'“]))((?:~|\.{0,2})?/?[^\s`"'()<>“”]*\.(?:png|jpe?g|webp|gif|heic|tiff|bmp|mp4|mov|m4v|webm|mp3|m4a|aac|wav|aiff?|aifc|flac|caf|ogg|oga|opus|pdf|obj|stl|ply|usdz|usda|usdc|usd|gltf|glb|abc|docx|doc|pages))(?=$|[\s)`"'”.,;:!?])"#,
        options: [.caseInsensitive, .anchorsMatchLines])
    /// A path in backticks, which may hold spaces.
    private static let quotedPath = try! NSRegularExpression(
        pattern: #"`([^`\n]+\.(?:png|jpe?g|webp|gif|heic|tiff|bmp|mp4|mov|m4v|webm|mp3|m4a|aac|wav|aiff?|aifc|flac|caf|ogg|oga|opus|pdf|obj|stl|ply|usdz|usda|usdc|usd|gltf|glb|abc|docx|doc|pages))`"#, options: .caseInsensitive)
    /// Claude Code's note of where it cached an image block it just showed.
    private static let cachedImageNote = try! NSRegularExpression(pattern: #"\[Image: source: [^\]]+\]"#)

    /// Media in assistant text: Markdown images, links to media, bare media
    /// URLs, and paths to media files that exist (relative ones resolved
    /// against `directory`).
    static func references(inText text: String, directory: URL?) -> [AgentMedia] {
        var found: [AgentMedia] = []
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var claimed: [NSRange] = []
        func add(_ media: AgentMedia?) { if let media, !found.contains(media) { found.append(media) } }

        for match in markdownImage.matches(in: text, range: whole) {
            claimed.append(match.range)
            let target = ns.substring(with: match.range(at: 1))
            add(media(forTarget: target, directory: directory, assumeImage: true))
        }
        for match in markdownLink.matches(in: text, range: whole) {
            claimed.append(match.range)
            add(media(forTarget: ns.substring(with: match.range(at: 1)), directory: directory, assumeImage: false))
        }
        for match in bareURL.matches(in: text, range: whole) where !claimed.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            claimed.append(match.range)
            var string = ns.substring(with: match.range)
            while let last = string.last, ".,;:!?".contains(last) { string.removeLast() }
            if let url = URL(string: string) { add(remoteMedia(url, hint: nil)) }
        }
        for match in quotedPath.matches(in: text, range: whole) where !claimed.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            let target = ns.substring(with: match.range(at: 1))
            guard !target.hasPrefix("http") else { continue }
            if let item = media(forTarget: target, directory: directory, assumeImage: false, requireExisting: true) {
                claimed.append(match.range)
                add(item)
            }
        }
        for match in localPath.matches(in: text, range: whole) where !claimed.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            add(media(forTarget: ns.substring(with: match.range(at: 1)), directory: directory, assumeImage: false, requireExisting: true))
        }
        return found
    }

    /// The text with Markdown image syntax removed (the images show below it).
    static func strippingImages(_ text: String) -> String {
        let ns = text as NSString
        let stripped = markdownImage.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        return stripped.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func media(forTarget target: String, directory: URL?, assumeImage: Bool, requireExisting: Bool = false) -> AgentMedia? {
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            guard let url = URL(string: target) else { return nil }
            return remoteMedia(url, hint: assumeImage ? .image : nil)
        }
        let file: URL
        if target.hasPrefix("file://"), let url = URL(string: target) {
            file = url
        } else {
            let decoded = target.removingPercentEncoding ?? target
            let expanded = (decoded as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { file = URL(fileURLWithPath: expanded) }
            else if let directory { file = directory.appendingPathComponent(expanded).standardizedFileURL }
            else { return nil }
        }
        guard let kind = AgentMedia.kind(ofExtension: file.pathExtension) ?? (assumeImage ? .image : nil) else { return nil }
        if requireExisting || !target.hasPrefix("/") {
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        }
        return AgentMedia(url: file, kind: kind)
    }

    private static func remoteMedia(_ url: URL, hint: AgentMedia.Kind?) -> AgentMedia? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        if let kind = AgentMedia.kind(ofExtension: url.pathExtension) { return AgentMedia(url: url, kind: kind) }
        // Some hosts name the format in the query (`?format=png`).
        if let format = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { ["format", "fm", "ext"].contains($0.name.lowercased()) })?.value,
           let kind = AgentMedia.kind(ofExtension: format) {
            return AgentMedia(url: url, kind: kind)
        }
        return hint.map { AgentMedia(url: url, kind: $0) }
    }

    /// Media in a tool's result: MCP image blocks (saved to `cache`),
    /// resource links, and media URLs or paths in its text or JSON.
    /// `content` is a string or an array of content blocks, in Claude's
    /// (`source.data`) or MCP's (`data` + `mimeType`) shape.
    static func references(inToolResult content: Any?, directory: URL?, cache: URL) -> [AgentMedia] {
        var found: [AgentMedia] = []
        func add(_ items: [AgentMedia]) { for item in items where !found.contains(item) { found.append(item) } }
        if let text = content as? String {
            add(references(inResultText: text, directory: directory))
        } else if let blocks = content as? [[String: Any]] {
            for block in blocks {
                switch block["type"] as? String {
                case "image":
                    let source = block["source"] as? [String: Any]
                    let base64 = source?["data"] as? String ?? block["data"] as? String
                    let mime = source?["media_type"] as? String ?? block["mimeType"] as? String ?? "image/png"
                    if let url = source?["url"] as? String, let remote = URL(string: url) {
                        add([AgentMedia(url: remote, kind: .image)])
                    } else if let base64, let data = Data(base64Encoded: base64), let file = save(data, mime: mime, in: cache) {
                        add([AgentMedia(url: file, kind: .image)])
                    }
                case "document":
                    // Claude's PDF block: base64 or a URL.
                    let source = block["source"] as? [String: Any]
                    let mime = source?["media_type"] as? String ?? "application/pdf"
                    guard AgentMedia.kind(ofMIME: mime) == .pdf else { break }
                    if let url = source?["url"] as? String, let remote = URL(string: url) {
                        add([AgentMedia(url: remote, kind: .pdf)])
                    } else if let base64 = source?["data"] as? String, let data = Data(base64Encoded: base64),
                              let file = save(data, mime: mime, in: cache) {
                        add([AgentMedia(url: file, kind: .pdf)])
                    }
                case "audio":
                    // MCP's audio block (speech or sound a tool made): base64 and its type.
                    let mime = block["mimeType"] as? String ?? "audio/wav"
                    if let base64 = block["data"] as? String, let data = Data(base64Encoded: base64),
                       AgentMedia.kind(ofMIME: mime) == .audio, let file = save(data, mime: mime, in: cache) {
                        add([AgentMedia(url: file, kind: .audio)])
                    }
                case "text":
                    add(references(inResultText: block["text"] as? String ?? "", directory: directory))
                case "resource_link", "resource":
                    let resource = block["resource"] as? [String: Any] ?? block
                    // An embedded MCP resource carries its bytes.
                    if let blob = resource["blob"] as? String, let mime = resource["mimeType"] as? String,
                       let kind = AgentMedia.kind(ofMIME: mime), let data = Data(base64Encoded: blob),
                       let file = save(data, mime: mime, in: cache) {
                        add([AgentMedia(url: file, kind: kind)])
                    } else if let uri = resource["uri"] as? String, let url = URL(string: uri) {
                        let kind = (resource["mimeType"] as? String).flatMap(AgentMedia.kind(ofMIME:)) ?? AgentMedia.kind(ofExtension: url.pathExtension)
                        if let kind { add([AgentMedia(url: url, kind: kind)]) }
                    }
                default:
                    break
                }
            }
        } else if let object = content {
            add(walk(object, hint: nil, directory: directory))
        }
        return found
    }

    private static func references(inResultText text: String, directory: URL?) -> [AgentMedia] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.first == "{" || trimmed.first == "[",
           let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
            return walk(json, hint: nil, directory: directory)
        }
        let ns = text as NSString
        let cleaned = cachedImageNote.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        return references(inText: cleaned, directory: directory)
    }

    /// URLs under keys like `image_url` or `videos` count even without an
    /// extension; upload targets don't.
    private static func walk(_ value: Any, hint: AgentMedia.Kind?, directory: URL?) -> [AgentMedia] {
        var found: [AgentMedia] = []
        func add(_ items: [AgentMedia]) { for item in items where !found.contains(item) { found.append(item) } }
        switch value {
        case let dictionary as [String: Any]:
            for key in dictionary.keys.sorted() {
                let lower = key.lowercased()
                if lower.contains("upload") || lower.contains("input") || lower.contains("reference") { continue }
                var keyHint = hint
                if lower.contains("video") || lower.contains("mp4") { keyHint = .video }
                else if lower.contains("audio") || lower.contains("sound") || lower.contains("speech") { keyHint = .audio }
                else if lower.contains("pdf") { keyHint = .pdf }
                else if lower.contains("image") || lower.contains("img") || lower.contains("thumbnail") || lower.contains("picture") { keyHint = .image }
                let mime = (dictionary["mimeType"] as? String ?? dictionary["mime_type"] as? String ?? dictionary["content_type"] as? String)
                    .flatMap(AgentMedia.kind(ofMIME:))
                add(walk(dictionary[key]!, hint: mime ?? keyHint, directory: directory))
            }
        case let array as [Any]:
            for element in array { add(walk(element, hint: hint, directory: directory)) }
        case let string as String:
            if string.hasPrefix("http://") || string.hasPrefix("https://") {
                if let url = URL(string: string), let media = remoteMedia(url, hint: hint) { add([media]) }
            } else if string.hasPrefix("/") || string.hasPrefix("~/") {
                if let media = media(forTarget: string, directory: directory, assumeImage: false, requireExisting: true) { add([media]) }
            }
        default:
            break
        }
        return found
    }

    /// Writes decoded image bytes once, named by their hash.
    static func save(_ data: Data, mime: String, in directory: URL) -> URL? {
        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "png"
        let name = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }
}

/// Downloads remote media to a cache (so it can be saved, revealed, and
/// played) and makes thumbnails, all off the main thread.
actor AgentMediaLoader {
    static let shared = AgentMediaLoader()

    /// Where tool images and downloads are kept.
    static let directory: URL = {
        if AppState.isTesting { return AppState.supportDirectory.appendingPathComponent("AgentMedia", isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.grant.catalog/AgentMedia", isDirectory: true)
    }()

    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private let thumbnails: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()
    private var downloads: [URL: Task<URL?, Never>] = [:]

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = ["User-Agent": "Catalog/1.0 (macOS notes and Wikipedia reader)"]
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration)
    }()

    /// A local copy: the file itself, or the cached download.
    func localFile(_ media: AgentMedia) async -> URL? {
        if media.url.isFileURL { return FileManager.default.fileExists(atPath: media.url.path) ? media.url : nil }
        let name = SHA256.hash(data: Data(media.url.absoluteString.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let fallback = switch media.kind { case .video: "mp4"; case .audio: "m4a"; case .pdf: "pdf"; case .image: "png"; case .model: "glb"; case .document: "docx" }
        let ext = media.url.pathExtension.isEmpty ? fallback : media.url.pathExtension.lowercased()
        let target = Self.directory.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: target.path) { return target }
        if let running = downloads[media.url] { return await running.value }
        let source = media.url
        let task = Task.detached(priority: .userInitiated) { () -> URL? in
            guard let (temporary, response) = try? await Self.session.download(from: source),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            do { try FileManager.default.moveItem(at: temporary, to: target) } catch { return nil }
            return target
        }
        downloads[media.url] = task
        let file = await task.value
        downloads[media.url] = nil
        Self.log("download \(file == nil ? "failed" : "ok") \(media.url.absoluteString)")
        return file
    }

    /// A thumbnail no larger than `pixels`: the image downsampled, or a
    /// video's early frame.
    func thumbnail(_ media: AgentMedia, pixels: Int) async -> CGImage? {
        let key = "\(pixels)|\(media.id)" as NSString
        if let hit = thumbnails.object(forKey: key) { return hit.image }
        guard let file = await localFile(media) else { return nil }
        let image: CGImage? = await Task.detached(priority: .userInitiated) {
            switch media.kind {
            case .image:
                guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                ] as CFDictionary)
            case .video:
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: pixels, height: pixels)
                return try? await generator.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image
            case .audio:
                // Its cover art, else its waveform on a tile.
                return MediaThumbnail.audioPicture(file, pixels: pixels)
            case .pdf:
                return PDFThumbnail.render(file, pixels: pixels)
            case .model:
                return ModelThumbnail.render(file, pixels: pixels)
            case .document:
                return DocumentThumbnail.render(file, pixels: pixels)
            }
        }.value
        if let image { thumbnails.setObject(Box(image), forKey: key, cost: image.bytesPerRow * image.height) }
        Self.log("thumbnail \(media.kind.rawValue) \(image.map { "\($0.width)x\($0.height)" } ?? "failed") \(media.url.lastPathComponent)")
        return image
    }

    /// Test runs: with `CATALOG_MEDIA_LOG=path`, media loading and the
    /// lightbox log what they do.
    nonisolated static func log(_ line: String) {
        guard AppState.isTesting, let path = ProcessInfo.processInfo.environment["CATALOG_MEDIA_LOG"] else { return }
        let entry = Data((line + "\n").utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write(entry); try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: entry)
        }
    }
}
