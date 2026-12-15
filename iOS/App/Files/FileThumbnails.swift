import SwiftUI
import QuickLookThumbnailing
import CatalogCore

/// A listing row's icon: a thumbnail for images, movies, PDFs and 3D
/// models (made lazily when the row shows, a few at a time, and kept in
/// memory by path, size and date), otherwise the kind's symbol.
struct FileIcon: View {
    let entry: FileEntry
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: UIImage?

    static let side: CGFloat = 30

    private var wantsThumbnail: Bool {
        !entry.isDirectory && entry.cloud == .local && FileThumbnails.kinds.contains(entry.kind)
    }

    var body: some View {
        ZStack {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.side, height: Self.side)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(theme.hairline, lineWidth: 0.5))
                    .overlay(alignment: .bottomTrailing) {
                        if entry.kind == .video {
                            Image(systemName: "play.fill").font(.system(size: 8)).foregroundStyle(.white)
                                .padding(2).background(.black.opacity(0.45), in: Circle()).offset(x: 2, y: 2)
                        }
                    }
                    .accessibilityIdentifier("thumbnail.\(entry.name)")
            } else {
                Image(systemName: entry.kind.symbolName)
                    .font(.title3)
                    .foregroundStyle(entry.isDirectory ? theme.accent : theme.secondary)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .task(id: FileThumbnails.key(entry)) {
            guard wantsThumbnail else { thumbnail = nil; return }
            thumbnail = await FileThumbnails.shared.thumbnail(for: entry, side: Self.side, scale: scale)
        }
    }
}

actor FileThumbnails {
    static let shared = FileThumbnails()
    static let kinds: Set<FileKind> = [.image, .video, .pdf, .model]
    /// Thumbnails being made at once (Quick Look queues the rest anyway,
    /// but this keeps a fast scroll from flooding it).
    private static let concurrent = 3

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    nonisolated static func key(_ entry: FileEntry) -> String {
        "\(entry.url.path)|\(entry.size ?? -1)|\(entry.modified?.timeIntervalSince1970 ?? 0)"
    }

    func cached(_ entry: FileEntry) -> UIImage? { cache.object(forKey: Self.key(entry) as NSString) }

    func thumbnail(for entry: FileEntry, side: CGFloat, scale: CGFloat) async -> UIImage? {
        let key = Self.key(entry) as NSString
        if let image = cache.object(forKey: key) { return image }
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return nil }
        if let image = cache.object(forKey: key) { return image }
        let image: UIImage?
        if entry.kind == .model {
            // Big models aren't worth loading for a 30-point icon.
            guard (entry.size ?? 0) <= 32 * 1024 * 1024, ModelFile.isThumbnailable(entry.url) else { return nil }
            // Quick Look renders USDZ only; the studio renders the rest.
            let pixels = Int(side * scale * 2)
            let url = entry.url
            image = await Task.detached(priority: .utility) { ModelThumbnail.render(url, pixels: pixels).map(UIImage.init(cgImage:)) }.value
        } else {
            let request = QLThumbnailGenerator.Request(fileAt: entry.url, size: CGSize(width: side * 2, height: side * 2), scale: scale,
                                                       representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    private func acquire() async {
        if running < Self.concurrent { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
}
