import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// The editing half of Sources/Catalog/Agent/AgentRoster.swift (`create`,
// `update`, `delete`, `memories`, `sanitizedName`, `nameProblem`, the file
// helpers and `AgentAvatarImage`), adapted: UI-free, every read and write
// coordinated, avatars from image data instead of NSImage, and `model`.

public enum AgentProfileError: LocalizedError, Equatable {
    case invalidName
    case duplicateName(String)
    case notFound

    public var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a name with at least one letter or number."
        case .duplicateName(let name): "There’s already an agent named “\(name)”."
        case .notFound: "That agent no longer exists."
        }
    }
}

extension AgentProfiles {
    public static let starterMemoryIndex = """
    # Memory index: one line per memory file in this folder, as - [Title](file.md): what it holds.

    """

    /// `<workspace>/agent-memories`.
    public static func folder(in workspace: URL) -> URL {
        workspace.appendingPathComponent(folderName, isDirectory: true)
    }

    /// The display name made filesystem-safe: case and spaces kept; `/`,
    /// `:`, control characters and leading dots removed.
    public static func sanitizedName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
            .map(Character.init))
        cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while cleaned.hasPrefix(".") || cleaned.hasPrefix(" ") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        guard cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return String(cleaned.prefix(64)).trimmingCharacters(in: .whitespaces)
    }

    /// Why `name` can't name a new agent in `workspace`, or nil when it can.
    public static func nameProblem(_ name: String, agents: [AgentProfile], workspace: URL) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a name." }
        let safe = sanitizedName(trimmed)
        if safe.isEmpty { return AgentProfileError.invalidName.errorDescription }
        if let taken = conflict(for: safe, agents: agents, workspace: workspace) { return AgentProfileError.duplicateName(taken).errorDescription }
        return nil
    }

    private static func conflict(for safe: String, agents: [AgentProfile], workspace: URL) -> String? {
        if let agent = agents.first(where: { $0.name.caseInsensitiveCompare(safe) == .orderedSame
                                              || $0.folderName.caseInsensitiveCompare(safe) == .orderedSame }) {
            return agent.name
        }
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: folder(in: workspace).path)) ?? []
        return folders.first { $0.caseInsensitiveCompare(safe) == .orderedSame }
    }

    /// Makes `<workspace>/agent-memories/<name>/` with agent.json,
    /// instructions.md, MEMORY.md and (optionally) avatar.png.
    @discardableResult
    public static func create(name: String, instructions: String, tagline: String? = nil, avatar: Data? = nil, model: String? = nil,
                              in workspace: URL, existing: [AgentProfile]) throws -> AgentProfile {
        let safe = sanitizedName(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !safe.isEmpty else { throw AgentProfileError.invalidName }
        if let taken = conflict(for: safe, agents: existing, workspace: workspace) { throw AgentProfileError.duplicateName(taken) }
        let directory = folder(in: workspace).appendingPathComponent(safe, isDirectory: true)
        try createDirectory(directory)
        let id = UUID()
        var json: [String: Any] = ["id": id.uuidString, "name": safe, "created": ISO8601DateFormatter().string(from: Date())]
        if let tagline = tagline?.trimmingCharacters(in: .whitespacesAndNewlines), !tagline.isEmpty { json["tagline"] = tagline }
        if let model, !model.isEmpty { json["model"] = model }
        do {
            if let avatar, let png = AgentAvatarImage.pngData(from: avatar) {
                try CoordinatedFiles.write(png, to: directory.appendingPathComponent("avatar.png"))
                json["avatar"] = "avatar.png"
            }
            try writeJSON(json, to: directory)
            try CoordinatedFiles.write(Data(normalized(instructions).utf8), to: directory.appendingPathComponent("instructions.md"))
            try CoordinatedFiles.write(Data(starterMemoryIndex.utf8), to: directory.appendingPathComponent("MEMORY.md"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        guard let profile = load(directory) else { throw AgentProfileError.notFound }
        return profile
    }

    /// Changes what's given. An empty tagline goes back to the instructions'
    /// first sentence; `model: .some(nil)` clears the agent's model.
    @discardableResult
    public static func update(_ profile: AgentProfile, instructions: String? = nil, tagline: String? = nil, avatar: Data? = nil,
                              model: String?? = nil) throws -> AgentProfile {
        let directory = profile.directory
        guard CoordinatedFiles.exists(directory.appendingPathComponent("agent.json")) else { throw AgentProfileError.notFound }
        if let instructions {
            try CoordinatedFiles.write(Data(normalized(instructions).utf8), to: directory.appendingPathComponent("instructions.md"))
        }
        if tagline != nil || avatar != nil || model != nil {
            // Keys this device doesn't know (the Mac's, or later ones) are kept.
            var json = readJSON(in: directory) ?? ["id": profile.id.uuidString, "name": profile.name]
            if let tagline {
                let trimmed = tagline.trimmingCharacters(in: .whitespacesAndNewlines)
                json["tagline"] = trimmed.isEmpty ? nil : trimmed
            }
            if let avatar {
                guard let png = AgentAvatarImage.pngData(from: avatar) else { throw CoordinatedFiles.Failure("That picture couldn’t be read.") }
                try replaceAvatar(in: directory, data: png, ext: "png")
                json["avatar"] = "avatar.png"
            }
            if let model {
                if let model, !model.isEmpty { json["model"] = model } else { json["model"] = nil }
            }
            try writeJSON(json, to: directory)
        }
        guard let updated = load(directory) else { throw AgentProfileError.notFound }
        return updated
    }

    /// Moves the agent's folder, memories and all, to the Trash / Recently Deleted.
    public static func delete(_ profile: AgentProfile) throws {
        try CoordinatedFiles.delete(profile.directory)
    }

    /// The agent's Markdown files other than instructions.md (subfolders
    /// included): MEMORY.md first, then the most recently modified.
    public static func memories(of profile: AgentProfile) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let base = profile.directory.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(at: profile.directory, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [(url: URL, modified: Date)] = []
        var index: URL?
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let atTop = url.deletingLastPathComponent().resolvingSymlinksInPath().path == base
            if atTop && url.lastPathComponent == "instructions.md" { continue }
            if atTop && url.lastPathComponent == "MEMORY.md" { index = url; continue }
            files.append((url, values?.contentModificationDate ?? .distantPast))
        }
        files.sort { $0.modified != $1.modified ? $0.modified > $1.modified
                     : $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        return (index.map { [$0] } ?? []) + files.map(\.url)
    }

    // MARK: Files

    static func normalized(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : trimmed + "\n"
    }

    public static func readJSON(in directory: URL) -> [String: Any]? {
        guard let data = try? CoordinatedFiles.read(directory.appendingPathComponent("agent.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// As the Mac writes it: pretty-printed, sorted keys, unescaped slashes, a trailing newline.
    public static func writeJSON(_ json: [String: Any], to directory: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try CoordinatedFiles.write(data + Data("\n".utf8), to: directory.appendingPathComponent("agent.json"))
    }

    /// Writes `avatar.<ext>`, then removes other avatar.* files.
    static func replaceAvatar(in directory: URL, data: Data, ext: String) throws {
        let target = directory.appendingPathComponent("avatar.\(ext)")
        try CoordinatedFiles.write(data, to: target)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where (name as NSString).deletingPathExtension == "avatar" && name != target.lastPathComponent
            && avatarExtensions.contains((name as NSString).pathExtension.lowercased()) {
            try? CoordinatedFiles.delete(directory.appendingPathComponent(name))
        }
    }

    private static func createDirectory(_ url: URL) throws {
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) } catch { failure = error }
        }
        if let error = coordinationError ?? failure { throw error }
    }
}

/// Avatars are stored square, at most 512 pixels, as PNG (as on the Mac).
public enum AgentAvatarImage {
    public static let maxPixels = 512

    /// Center-crops to a square, scales down to at most `maxPixels`, and encodes PNG.
    public static func pngData(from data: Data, maxPixels: Int = maxPixels) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // Decode no larger than needed (the short side ends up at most maxPixels).
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels * 4,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let side = min(image.width, image.height)
        guard side > 0, let cropped = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let target = min(side, maxPixels)
        guard let context = CGContext(data: nil, width: target, height: target, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: target, height: target))
        guard let square = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, square, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
