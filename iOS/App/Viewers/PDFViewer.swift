import SwiftUI
import PDFKit
import CatalogCore

/// PDFs, with PDFKit: continuous vertical scroll, pinch zoom, a page
/// indicator, search, a pages / contents sheet, and the last position
/// remembered per file. The document opens off the main thread (PDFKit
/// reads pages lazily and renders tiles in the background, so a large,
/// image-heavy file doesn't stall scrolling); it reloads in place, at the
/// same spot, when the file's version changes.
struct PDFViewer: FileViewer {
    static let identifier = "pdf"
    static let kinds: Set<FileKind> = [.pdf]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(PDFFileView(file: file))
    }
}

/// A `PDFDocument` handed across from the loading thread.
struct PDFDocumentBox: @unchecked Sendable {
    let document: PDFDocument
}

struct PDFFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @Environment(AppModel.self) private var model
    @State private var watcher: FileVersionWatcher
    @State private var controller = PDFController()
    @State private var phase: Phase = .loading
    @State private var searching = false
    @State private var showingContents = false
    @State private var password = ""
    @FocusState private var searchFocused: Bool

    enum Phase: Equatable { case loading, ready, locked, failed(String) }

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    var body: some View {
        ZStack {
            PDFKitView(controller: controller)
                .ignoresSafeArea(edges: .bottom)
                .opacity(phase == .ready ? 1 : 0)
                .accessibilityIdentifier("pdf.viewer")
            switch phase {
            case .loading:
                ProgressView()
            case .locked:
                lockedView
            case .failed(let message):
                ContentUnavailableView("Can’t Open This PDF", systemImage: "doc.text.image", description: Text(message))
            case .ready:
                EmptyView()
            }
        }
        .overlay(alignment: .top) { if searching { searchBar } }
        .overlay(alignment: .bottom) {
            if phase == .ready, controller.pageCount > 0, !searching || controller.matches.isEmpty {
                // Dark glass whatever the theme: it sits over white pages.
                Text("\(controller.pageIndex + 1) of \(controller.pageCount)")
                    .font(theme.interface(.footnote, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular.tint(.black.opacity(0.55)), in: Capsule())
                    .padding(.bottom, 12)
                .accessibilityIdentifier("pdf.page")
                .accessibilityLabel("Page \(controller.pageIndex + 1) of \(controller.pageCount)")
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if phase == .ready {
                    Button { toggleSearch() } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Search")
                        .accessibilityIdentifier("pdf.search")
                    Button { showingContents = true } label: { Image(systemName: "list.bullet.rectangle") }
                        .accessibilityLabel("Pages and Contents")
                        .accessibilityIdentifier("pdf.contents")
                }
            }
        }
        .sheet(isPresented: $showingContents) {
            PDFContentsSheet(controller: controller, url: file.url)
                .environment(\.theme, theme)
                .presentationDetents([.medium, .large])
        }
        .watching(watcher)
        .task(id: watcher.version) { await load() }
        .onDisappear { controller.savePosition() }
    }

    private var lockedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.doc").font(.largeTitle).foregroundStyle(theme.secondary)
            Text("This PDF is locked").font(theme.interface(.headline))
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .onSubmit(unlock)
                .accessibilityIdentifier("pdf.password")
            Button("Unlock", action: unlock).buttonStyle(.glassProminent)
        }
        .padding()
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.secondary)
            TextField("Search", text: Binding(get: { controller.query }, set: { controller.search($0) }))
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { controller.step(1) }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("pdf.searchField")
            if controller.isSearching { ProgressView().controlSize(.small) }
            if !controller.query.isEmpty {
                Text(controller.matches.isEmpty ? (controller.isSearching ? "" : "None")
                     : "\(controller.matchIndex + 1)/\(controller.matches.count)")
                    .font(theme.interface(.footnote)).monospacedDigit().foregroundStyle(theme.secondary)
                    .accessibilityIdentifier("pdf.matchCount")
                Button { controller.step(-1) } label: { Image(systemName: "chevron.up") }.disabled(controller.matches.isEmpty)
                Button { controller.step(1) } label: { Image(systemName: "chevron.down") }.disabled(controller.matches.isEmpty)
            }
            Button("Done") { toggleSearch() }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private func toggleSearch() {
        searching.toggle()
        if searching { searchFocused = true } else { controller.search("") }
    }

    private func load() async {
        let url = file.url
        let first = controller.document == nil
        let started = Date()
        let box = await Task.detached(priority: .userInitiated) { () -> PDFDocumentBox? in
            guard let document = PDFDocument(url: url) else { return nil }
            // Parse the pages' dictionaries here rather than on the main
            // thread when the view lays them out.
            if !document.isLocked {
                for index in 0..<min(document.pageCount, 2000) { _ = document.page(at: index)?.bounds(for: .mediaBox) }
            }
            return PDFDocumentBox(document: document)
        }.value
        guard !Task.isCancelled else { return }
        guard let document = box?.document else {
            phase = .failed("The file may be damaged or isn’t a PDF.")
            return
        }
        controller.defaults = model.settings.defaults
        controller.memoryKey = ViewerMemory.key("pdf", file)
        let shown = Date()
        controller.show(document, restoring: first)
        phase = document.isLocked ? .locked : .ready
        ViewerFixtures.MainThreadWatchdog.log(String(format: "pdf %@: %d pages, opened off main in %.0f ms, shown on main in %.0f ms (version %d)",
                                                     file.name, document.pageCount, shown.timeIntervalSince(started) * 1000,
                                                     Date().timeIntervalSince(shown) * 1000, watcher.version))
    }

    private func unlock() {
        guard let document = controller.document else { return }
        if document.unlock(withPassword: password) {
            password = ""
            controller.show(document, restoring: true)
            phase = .ready
        } else {
            password = ""
        }
    }
}

/// The PDF view and what the SwiftUI chrome shows about it.
@MainActor @Observable
final class PDFController {
    let view: PDFView = {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.backgroundColor = .clear
        view.pageShadowsEnabled = true
        view.pageBreakMargins = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        return view
    }()
    private(set) var document: PDFDocument?
    private(set) var pageIndex = 0
    private(set) var pageCount = 0
    private(set) var query = ""
    private(set) var matches: [PDFSelection] = []
    private(set) var matchIndex = 0
    private(set) var isSearching = false
    @ObservationIgnored var defaults: UserDefaults?
    @ObservationIgnored var memoryKey = ""
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var findObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pageChanged() }
        })
    }

    /// Shows `document`: at the remembered place the first time, at the
    /// current place on a reload.
    func show(_ document: PDFDocument, restoring: Bool) {
        let current = anchor()
        let scale = view.scaleFactor
        let reloading = self.document != nil && !restoring
        stopSearch()
        self.document = document
        view.document = document
        pageCount = document.pageCount
        if reloading, let current {
            view.scaleFactor = scale
            restore(current)
        } else if restoring, let saved = defaults?.array(forKey: memoryKey) as? [Double], saved.count == 2 {
            restore(Anchor(page: Int(saved[0]), top: CGFloat(saved[1])))
        }
        pageChanged()
        listenForMatches(document)
    }

    /// Where the reader is: the page at the top and how far its top edge
    /// sits from the view's top, in page points (so it survives zoom).
    /// (`currentDestination` round-trips with a drift of about a screen.)
    struct Anchor { var page: Int; var top: CGFloat }

    private func anchor() -> Anchor? {
        guard let document, let page = view.currentPage, view.scaleFactor > 0 else { return nil }
        let rect = view.convert(page.bounds(for: view.displayBox), from: page)
        return Anchor(page: document.index(for: page), top: rect.minY / view.scaleFactor)
    }

    private func restore(_ anchor: Anchor) {
        guard let document, document.pageCount > 0,
              let page = document.page(at: min(max(anchor.page, 0), document.pageCount - 1)) else { return }
        view.layoutDocumentView()
        view.go(to: page)
        guard let scroll = scrollView else { return }
        let now = view.convert(page.bounds(for: view.displayBox), from: page).minY
        var offset = scroll.contentOffset
        offset.y += now - anchor.top * view.scaleFactor
        let maxY = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        offset.y = min(max(offset.y, -scroll.adjustedContentInset.top), maxY)
        scroll.setContentOffset(offset, animated: false)
    }

    private var scrollView: UIScrollView? {
        func find(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        return find(view)
    }

    func go(page index: Int, point: CGPoint? = nil) {
        guard let document, document.pageCount > 0 else { return }
        let page = document.page(at: min(max(index, 0), document.pageCount - 1))!
        if let point {
            view.go(to: PDFDestination(page: page, at: point))
        } else {
            view.go(to: page)
        }
        pageChanged()
    }

    private func pageChanged() {
        guard let document, let page = view.currentPage else { return }
        pageIndex = document.index(for: page)
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.savePosition()
        }
    }

    func savePosition() {
        guard document != nil, !memoryKey.isEmpty, let anchor = anchor(), anchor.top.isFinite else { return }
        defaults?.set([Double(anchor.page), Double(anchor.top)], forKey: memoryKey)
    }

    // MARK: Search

    func search(_ text: String) {
        query = text
        stopSearch()
        guard let document, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isSearching = true
        // Searches in the background; matches arrive as notifications.
        document.beginFindString(text, withOptions: [.caseInsensitive, .diacriticInsensitive])
    }

    func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + delta + matches.count) % matches.count
        reveal(matches[matchIndex])
    }

    private func stopSearch() {
        if let document, document.isFinding { document.cancelFindString() }
        matches = []
        matchIndex = 0
        isSearching = false
        view.highlightedSelections = nil
    }

    private func reveal(_ selection: PDFSelection) {
        view.highlightedSelections = matches.map { match in
            match.color = match === selection ? .systemOrange : UIColor.systemYellow.withAlphaComponent(0.6)
            return match
        }
        view.go(to: selection)
        pageChanged()
    }

    /// Matches arrive as notifications from PDFKit's search thread.
    private func listenForMatches(_ document: PDFDocument) {
        let center = NotificationCenter.default
        findObservers.forEach(center.removeObserver)
        findObservers = [
            center.addObserver(forName: .PDFDocumentDidFindMatch, object: document, queue: .main) { [weak self] note in
                guard let selection = note.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection else { return }
                let box = PDFSelectionBox(selection: selection)
                MainActor.assumeIsolated { self?.received(box.selection) }
            },
            center.addObserver(forName: .PDFDocumentDidEndFind, object: document, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finished() }
            },
        ]
    }

    private func received(_ selection: PDFSelection) {
        guard isSearching else { return }
        matches.append(selection)
        if matches.count == 1 { matchIndex = 0; reveal(selection) }
        else if matches.count % 25 == 0 { view.highlightedSelections = matches }
    }

    private func finished() {
        guard isSearching else { return }
        isSearching = false
        if !matches.isEmpty { reveal(matches[matchIndex]) }
    }
}

private struct PDFSelectionBox: @unchecked Sendable { let selection: PDFSelection }

struct PDFKitView: UIViewRepresentable {
    let controller: PDFController
    func makeUIView(context: Context) -> PDFView { controller.view }
    func updateUIView(_ view: PDFView, context: Context) {}
}

// MARK: - Pages and contents

/// Page thumbnails (rendered from a second copy of the document on a
/// background queue, so the viewer's copy stays on the main thread) and
/// the outline, if the PDF has one.
struct PDFContentsSheet: View {
    let controller: PDFController
    let url: URL
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var thumbnailer: PDFThumbnailer?
    @State private var outline: [PDFOutlineItem] = []

    var body: some View {
        NavigationStack {
            Group {
                if tab == 0 { pages } else { contents }
            }
            .navigationTitle("Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if !outline.isEmpty {
                        Picker("Show", selection: $tab) {
                            Text("Pages").tag(0)
                            Text("Contents").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear {
            thumbnailer = PDFThumbnailer(url: url)
            if let root = controller.document?.outlineRoot { outline = PDFOutlineItem.flatten(root, document: controller.document!) }
        }
        .accessibilityIdentifier("pdf.contentsSheet")
    }

    private var pages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 16) {
                    ForEach(0..<controller.pageCount, id: \.self) { index in
                        Button {
                            controller.go(page: index)
                            dismiss()
                        } label: {
                            VStack(spacing: 4) {
                                PDFPageThumbnail(index: index, thumbnailer: thumbnailer)
                                    .overlay {
                                        if index == controller.pageIndex {
                                            RoundedRectangle(cornerRadius: 3).stroke(theme.accent, lineWidth: 3)
                                        }
                                    }
                                Text("\(index + 1)").font(theme.interface(.caption)).foregroundStyle(theme.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding()
            }
            .onAppear { proxy.scrollTo(controller.pageIndex, anchor: .center) }
        }
    }

    private var contents: some View {
        List(outline) { item in
            Button {
                controller.go(page: item.page)
                dismiss()
            } label: {
                HStack {
                    Text(item.title).font(theme.interface(.body)).foregroundStyle(theme.foreground)
                        .padding(.leading, CGFloat(item.depth) * 16)
                    Spacer()
                    Text("\(item.page + 1)").font(theme.interface(.footnote)).foregroundStyle(theme.secondary).monospacedDigit()
                }
            }
        }
        .listStyle(.plain)
    }
}

struct PDFOutlineItem: Identifiable {
    let id: Int
    let title: String
    let depth: Int
    let page: Int

    @MainActor static func flatten(_ root: PDFOutline, document: PDFDocument) -> [PDFOutlineItem] {
        var items: [PDFOutlineItem] = []
        func visit(_ node: PDFOutline, depth: Int) {
            for index in 0..<node.numberOfChildren {
                guard let child = node.child(at: index), items.count < 2000 else { continue }
                let page = child.destination?.page.map { document.index(for: $0) } ?? 0
                items.append(PDFOutlineItem(id: items.count, title: child.label ?? "Untitled", depth: depth, page: page))
                if depth < 6 { visit(child, depth: depth + 1) }
            }
        }
        visit(root, depth: 0)
        return items
    }
}

/// Renders page thumbnails one at a time on its own queue, from its own
/// `PDFDocument` (PDFKit objects aren't shared across threads).
final class PDFThumbnailer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pdf.thumbnails", qos: .userInitiated)
    private let url: URL
    private var document: PDFDocument?
    private let cache = NSCache<NSNumber, UIImage>()

    init(url: URL) { self.url = url }

    func cached(_ index: Int) -> UIImage? { cache.object(forKey: NSNumber(value: index)) }

    func thumbnail(_ index: Int, side: CGFloat) async -> UIImage? {
        if let image = cached(index) { return image }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                if document == nil { document = PDFDocument(url: url) }
                guard let page = document?.page(at: index) else { continuation.resume(returning: nil); return }
                let image = page.thumbnail(of: CGSize(width: side, height: side * 1.4), for: .mediaBox)
                cache.setObject(image, forKey: NSNumber(value: index))
                continuation.resume(returning: image)
            }
        }
    }
}

struct PDFPageThumbnail: View {
    let index: Int
    let thumbnailer: PDFThumbnailer?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Color.white.opacity(0.5).aspectRatio(0.72, contentMode: .fit)
            }
        }
        .frame(height: 130)
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
        .task(id: index) {
            image = thumbnailer?.cached(index)
            if image == nil { image = await thumbnailer?.thumbnail(index, side: 220) }
        }
    }
}
