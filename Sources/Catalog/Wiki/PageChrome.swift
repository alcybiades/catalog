import SwiftUI
import AppKit

/// Geometry shared by the AppKit tab strip and the SwiftUI page bars. The
/// page bar sits one row below the tabs; content starts beneath both and
/// scrolls up under them, behind a Liquid Glass fade.
enum PageMetrics {
    static let tabBarHeight: CGFloat = TabBarView.cornerPadding + 31 + 8
    static let control: CGFloat = 36
    /// Horizontal inset, matching the tab strip's corner padding.
    static let inset: CGFloat = TabBarView.cornerPadding
    static let barTop: CGFloat = tabBarHeight + 2
    static let barBottom: CGFloat = barTop + control
    /// Where page content starts: below the bar, with room to breathe.
    static let contentTop: CGFloat = barBottom + 12
    /// The glass covers the tabs and the bar, fading out below them.
    static let glassHeight: CGFloat = barBottom + 64
}

/// One line of a page's table of contents.
struct OutlineEntry: Identifiable, Hashable {
    var id: String
    var title: String
    var level: Int
}

/// What the Share button hands to the system share sheet.
enum ShareSpec {
    case none
    case url(URL)
    /// A note plus the local images it embeds.
    case note(URL, images: [URL])
    case text(String)
}

/// Window-wide state the SwiftUI chrome reads: whether the assistant panel
/// is open, and the current page's outline and share items.
@MainActor @Observable
final class WindowChrome {
    /// Where the assistant is: tucked into its button, floating above the
    /// page's lower-right corner, or docked as the right sidebar.
    enum ChatMode { case closed, floating, docked }

    var chatMode = ChatMode.closed
    /// The floating panel shown while the docked sidebar is dragged out.
    var chatPreview = false
    /// False to swap the button and panel without the morph.
    var chatMorphAnimated = true
    var outline: [OutlineEntry] = []
    var share: ShareSpec = .none
    /// Images have no outline; the Contents button stays, disabled.
    var hasOutline = true
    /// The Wikipedia page on screen, if any, for its Back button.
    var page: WikiPage?

    @ObservationIgnored var toggleChat: () -> Void = {}
    @ObservationIgnored var jump: (OutlineEntry?) -> Void = { _ in }

    var chatOpen: Bool { chatMode != .closed }
    var chatFloating: Bool { chatMode == .floating || chatPreview }
}

// MARK: - Action cluster

/// The lower-left glass capsule: Contents and Share.
struct PageActions: View {
    let outline: [OutlineEntry]
    let contentsEnabled: Bool
    let share: ShareSpec
    /// nil jumps to the top.
    let onJump: (OutlineEntry?) -> Void

    private let width = PageMetrics.control + 4

    var body: some View {
        HStack(spacing: 0) {
            contents
            shareButton
        }
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(WikiTheme.foreground)
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var contents: some View {
        Menu {
            Button("Top") { onJump(nil) }
            if !outline.isEmpty { Divider() }
            ForEach(outline) { entry in
                Button(String(repeating: "    ", count: max(0, entry.level - 2)) + entry.title) { onJump(entry) }
            }
        } label: {
            Image(systemName: "list.bullet.indent")
                .frame(width: width, height: PageMetrics.control)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .frame(width: width, height: PageMetrics.control)
        .disabled(!contentsEnabled)
        .opacity(contentsEnabled ? 1 : 0.35)
        .help("Contents")
    }

    @ViewBuilder
    private var shareButton: some View {
        let icon = Image(systemName: "square.and.arrow.up").frame(width: width, height: PageMetrics.control)
        switch share {
        case .none:
            icon.opacity(0.35).help("Nothing to share yet")
        case .url(let url):
            ShareLink(item: url) { icon }.buttonStyle(.plain).help("Share")
        case .text(let text):
            ShareLink(item: text) { icon }.buttonStyle(.plain).help("Share")
        case .note(let url, let images) where images.isEmpty:
            ShareLink(item: url) { icon }.buttonStyle(.plain).help("Share")
        case .note(let url, let images):
            Menu {
                ShareLink("Note", item: url)
                ShareLink("Note and \(images.count) image\(images.count == 1 ? "" : "s")", items: [url] + images)
                ShareLink("Images only", items: images)
            } label: { icon }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .frame(width: width, height: PageMetrics.control)
                .help("Share")
        }
    }
}

/// The cluster for every page, hosted above the window's glass. It reads
/// the current page's outline and share items from the window chrome.
struct PageActionsView: View {
    let chrome: WindowChrome

    var body: some View {
        PageActions(outline: chrome.outline, contentsEnabled: chrome.hasOutline,
                    share: chrome.share, onJump: chrome.jump)
            .tint(WikiTheme.foreground)
            .preferredColorScheme(WikiTheme.colorScheme)
            .fixedSize()
    }
}

// MARK: - Assistant dock

/// The assistant's floating home in the page's lower-right corner: a glass
/// button that morphs into a chat panel, keeping its bottom-right corner
/// and corner radius, and morphs back when minimized. The hosting view is
/// always the open panel's size; it only takes clicks inside the button
/// while closed. Every layer fills that size, so only the glass and its
/// mask move: the panel's contents fade in where they sit, and the
/// minimize button lands under the pointer that opened the panel.
struct ChatDock: View {
    let chrome: WindowChrome
    let session: AgentSession
    let actions: AgentPanel.Actions

    static let size: CGFloat = 52
    /// Distance from the page's right edge.
    static let margin: CGFloat = 20
    /// Height the button and the status pill beneath it take from the
    /// page's bottom edge.
    static let clearance: CGFloat = size + 10 + 20 + 10
    static let panelSize = CGSize(width: 360, height: 560)
    static let morph = Animation.spring(response: 0.3, dampingFraction: 0.88)

    var body: some View {
        GeometryReader { proxy in
            let open = chrome.chatFloating
            let full = proxy.size
            let glass = open ? full : CGSize(width: Self.size, height: Self.size)
            let shape = RoundedRectangle(cornerRadius: Self.size / 2, style: .continuous)
            ZStack {
                // SwiftUI glass this large doesn't blur the page beneath, so
                // the open panel crossfades to AppKit glass.
                ZStack {
                    Color.clear
                        .glassEffect(.regular.interactive(), in: shape)
                        .opacity(open ? 0 : 1)
                    PanelGlass(tint: Self.panelTint, cornerRadius: Self.size / 2)
                        .opacity(open ? 1 : 0)
                }
                .frame(width: glass.width, height: glass.height)
                .shadow(color: .black.opacity(open ? 0.3 : 0), radius: 18, y: 6)
                .frame(width: full.width, height: full.height, alignment: .bottomTrailing)
                AgentPanel(session: session, style: .floating, actions: actions)
                    .frame(width: full.width, height: full.height)
                    .mask(alignment: .bottomTrailing) { shape.frame(width: glass.width, height: glass.height) }
                    .opacity(open ? 1 : 0)
                    .animation(chrome.chatMorphAnimated ? (open ? .easeOut(duration: 0.2) : .easeOut(duration: 0.1)) : nil,
                               value: open)
                    .allowsHitTesting(open)
                Button(action: chrome.toggleChat) {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(WikiTheme.foreground)
                        .frame(width: Self.size, height: Self.size)
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .help("Ask the Assistant (⌘J)")
                .accessibilityLabel("Assistant")
                .opacity(open ? 0 : 1)
                .scaleEffect(open ? 0.6 : 1)
                .allowsHitTesting(!open)
                .frame(width: full.width, height: full.height, alignment: .bottomTrailing)
            }
        }
        .animation(chrome.chatMorphAnimated ? Self.morph : nil, value: chrome.chatFloating)
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
    }

    /// The window's own tint keeps the chat legible over the page; opaque
    /// themes tint more, so the glass reads as their paper.
    static var panelTint: NSColor {
        let palette = Theme.palette
        return palette.background.withAlphaComponent(palette.backgroundOpacity < 1 ? 0.35 : 0.6)
    }
}

/// AppKit Liquid Glass for large SwiftUI panels (the open assistant, the
/// home search's suggestions), which SwiftUI's glass doesn't blur beneath.
struct PanelGlass: NSViewRepresentable {
    let tint: NSColor
    let cornerRadius: CGFloat

    /// Leaves clicks to the SwiftUI panel drawn over it.
    final class Glass: NSGlassEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Glass {
        Glass()
    }

    func updateNSView(_ glass: Glass, context: Context) {
        glass.tintColor = tint
        glass.cornerRadius = cornerRadius
    }
}

/// Where a floating panel dragged to the window's right edge will dock.
final class ChatDockHint: NSView, ThemeRefreshing {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        applyTheme()
        layer?.borderWidth = 1
        layer?.cornerRadius = ChatDock.size / 2
        layer?.cornerCurve = .continuous
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        layer?.backgroundColor = Theme.foreground.withAlphaComponent(0.10).cgColor
        layer?.borderColor = Theme.foreground.withAlphaComponent(0.35).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private(set) var isShowing = false

    func setShowing(_ showing: Bool) {
        guard showing != isShowing else { return }
        isShowing = showing
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            animator().alphaValue = showing ? 1 : 0
        }
    }
}

// MARK: - Glass

/// The glass behind the tab strip and page bar: AppKit's Liquid Glass, so
/// it samples whatever page scrolls beneath it (SwiftUI glass in a hosting
/// view doesn't blur the AppKit text view, or reliably its own scroll
/// content), fading out below the bar. Installed only while content is
/// under the tabs: a live backdrop otherwise keeps the window on the
/// slower compositing path.
final class PageGlassBackdrop: NSView, ThemeRefreshing {
    private var glass: NSGlassEffectView?
    private let fade = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.72).cgColor, NSColor.clear.cgColor]
        fade.locations = [0, 0.5, 1]
        // Layer coordinates are bottom-up here: opaque at the window's top.
        fade.startPoint = CGPoint(x: 0.5, y: 1)
        fade.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        CATransaction.commit()
        glass?.frame = bounds
    }

    var isShowing: Bool { glass != nil }

    func applyTheme() { glass?.tintColor = Self.tint }

    /// Just a touch of the window's own tint: the blur already keeps text
    /// over the glass legible, and more reads as a dark shadow under the bar.
    private static var tint: NSColor { Theme.background.withAlphaComponent(0.22) }

    func setShowing(_ showing: Bool) {
        guard showing != isShowing else { return }
        if showing {
            let glass = NSGlassEffectView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.cornerRadius = 0
            glass.tintColor = Self.tint
            glass.alphaValue = 0
            addSubview(glass)
            self.glass = glass
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                glass.animator().alphaValue = 1
            }
        } else if let glass {
            self.glass = nil
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                glass.animator().alphaValue = 0
            }, completionHandler: { glass.removeFromSuperview() })
        }
    }
}

// MARK: - Hosting

/// Hosts SwiftUI inside the AppKit window without letting it claim the
/// titlebar safe area or bridge into the window's (shape-only) toolbar.
final class PageHostingView<Content: View>: NSHostingView<Content> {
    /// Limits clicks to part of the view, in its own coordinates.
    var hitRegion: ((NSView, NSPoint) -> Bool)?
    /// Offered key equivalents before the content and the menus; true takes one.
    var onKeyEquivalent: ((NSEvent, NSView) -> Bool)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        sceneBridgingOptions = []
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hitRegion, let superview, !hitRegion(self, convert(point, from: superview)) { return nil }
        return super.hitTest(point)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onKeyEquivalent, onKeyEquivalent(event, self) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - Wikipedia tab

/// The root of a Wikipedia (or home) tab: the page and its full-window
/// image viewer. Its controls (Back, search, actions) live above the
/// window's glass, in `WikiBackButton`, `WikiSearchField`, and
/// `PageActionsView`.
struct WikiTabView: View {
    let page: WikiPage

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if let route = page.route {
                    ArticleScreen(route: route).id(route.id)
                } else {
                    HomeView()
                }
            }
            .opacity(page.viewer == nil ? 1 : 0)
            .allowsHitTesting(page.viewer == nil)
            .transition(.opacity)

            if let item = page.viewer {
                ImageViewer(image: item.image, caption: item.caption) {
                    withAnimation(.easeInOut(duration: 0.2)) { page.viewer = nil }
                }
                .padding(.top, PageMetrics.tabBarHeight - 12)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: page.route?.id)
        .animation(.easeInOut(duration: 0.2), value: page.viewer?.id)
        .environment(page)
        .environment(\.openURL, OpenURLAction { page.handle($0) })
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
    }
}

/// Wikipedia's Back button, at the start of the bar under the tabs.
struct WikiBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WikiTheme.foreground)
                .frame(width: PageMetrics.control, height: PageMetrics.control)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .help("Back (⌘[)")
        .preferredColorScheme(WikiTheme.colorScheme)
        .fixedSize()
    }
}

/// The article bar's search: a glass circle at the end of the bar, mirroring
/// Back, that widens into a search field. Return opens the title in this
/// tab; ⌘Return in a background tab and ⌘⇧Return in a new one, like links.
@MainActor @Observable
final class WikiSearch {
    var expanded = false {
        didSet {
            guard expanded != oldValue else { return }
            if !expanded { reset() }
            onExpandedChange?(expanded)
        }
    }
    var query = ""
    var suggestions: [String] = []
    var highlighted: Int?
    private(set) var focusRequest = 0

    /// Opens a title where the keys held at Return say.
    @ObservationIgnored var onSubmit: ((String, LinkTarget) -> Void)?
    /// The window watches for clicks away and restores the page's focus.
    @ObservationIgnored var onExpandedChange: ((Bool) -> Void)?

    func expand() {
        expanded = true
        focusRequest += 1
    }

    /// The highlighted suggestion, or else the typed text.
    var submission: String? {
        if let highlighted, suggestions.indices.contains(highlighted) { return suggestions[highlighted] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Folds away and opens the submission; false if there's nothing to open.
    @discardableResult
    func submit(_ title: String? = nil, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let title = title ?? submission else { return false }
        expanded = false
        onSubmit?(title, LinkTarget(modifiers: modifiers))
        return true
    }

    func moveHighlight(_ delta: Int) -> Bool {
        guard !suggestions.isEmpty else { return false }
        let next = (highlighted ?? -1) + delta
        highlighted = next < 0 ? nil : min(next, suggestions.count - 1)
        return true
    }

    private func reset() {
        query = ""
        suggestions = []
        highlighted = nil
    }
}

/// The search circle and the field it morphs into, widening toward the
/// bar's center. The hosting view is always the open field's size (with
/// room for suggestions); it only takes clicks inside the circle while
/// collapsed.
struct WikiSearchField: View {
    let search: WikiSearch
    @AppStorage(Theme.interfaceFontKey, store: AppState.defaults) private var interfaceFamily = Theme.defaultInterfaceFontFamily
    @FocusState private var focused: Bool

    static let width: CGFloat = 340
    static let rowHeight: CGFloat = 32
    /// The bar row plus six suggestions (Wikipedia's prefix search limit).
    static let height: CGFloat = PageMetrics.control + 1 + 6 * rowHeight + 16
    static let morph = Animation.spring(response: 0.34, dampingFraction: 0.84)
    private static let textSize: CGFloat = 14

    var body: some View {
        @Bindable var search = search
        let open = search.expanded
        let listed = open && !search.suggestions.isEmpty
        let control = PageMetrics.control
        let shape = RoundedRectangle(cornerRadius: control / 2, style: .continuous)
        GeometryReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button { search.expand() } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WikiTheme.foreground)
                            .frame(width: control, height: control)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(!open)
                    .help(open ? "" : "Search Wikipedia (⌘L)")
                    .accessibilityLabel("Search Wikipedia")
                    TextField("Search Wikipedia", text: $search.query)
                        .textFieldStyle(.plain)
                        .font(WikiTheme.interface(interfaceFamily, size: Self.textSize))
                        .foregroundStyle(WikiTheme.foreground)
                        .focused($focused)
                        .autocorrectionDisabled()
                        // onSubmit carries no event, so ⌘Return is read here;
                        // plain Return still goes through the field (and any
                        // input method's marked text) to onSubmit.
                        .onKeyPress(keys: [.return]) { press in
                            guard press.modifiers.contains(.command) else { return .ignored }
                            search.submit(modifiers: press.modifiers.contains(.shift) ? [.command, .shift] : .command)
                            return .handled
                        }
                        .onSubmit { search.submit(modifiers: NSEvent.modifierFlags) }
                        .onKeyPress(.downArrow) { search.moveHighlight(1) ? .handled : .ignored }
                        .onKeyPress(.upArrow) { search.moveHighlight(-1) ? .handled : .ignored }
                        .onKeyPress(.escape) {
                            search.expanded = false
                            return .handled
                        }
                        .padding(.trailing, 14)
                        .opacity(open ? 1 : 0)
                        .allowsHitTesting(open)
                }
                .frame(height: control)
                if listed {
                    Rectangle()
                        .fill(WikiTheme.hairline)
                        .frame(height: 1)
                        .padding(.horizontal, 14)
                    suggestionRows
                }
            }
            .frame(width: open ? proxy.size.width : control, alignment: .leading)
            .clipShape(shape)
            .overlay(shape.strokeBorder(WikiTheme.hairline, lineWidth: 1).opacity(listed ? 1 : 0))
            // Like the home search: the open list crossfades from SwiftUI
            // glass to AppKit glass, which blurs the page beneath.
            .background {
                ZStack {
                    Color.clear
                        .glassEffect(.regular.interactive(), in: shape)
                        .opacity(listed ? 0 : 1)
                    PanelGlass(tint: ChatDock.panelTint, cornerRadius: control / 2)
                        .opacity(listed ? 1 : 0)
                }
                .shadow(color: .black.opacity(listed ? 0.25 : 0), radius: 16, y: 6)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topTrailing)
        }
        .animation(Self.morph, value: open)
        .animation(.snappy(duration: 0.2), value: listed)
        .task(id: search.query) { await loadSuggestions() }
        .onChange(of: search.focusRequest) {
            // Once the field is in place under the circle.
            Task { focused = true }
        }
        .onChange(of: focused) { _, isFocused in
            guard !isFocused else { return }
            // Focus went elsewhere (another field, the assistant): fold away,
            // once any click on a suggestion has landed.
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                if !focused { search.expanded = false }
            }
        }
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
    }

    private var suggestionRows: some View {
        VStack(spacing: 0) {
            ForEach(Array(search.suggestions.enumerated()), id: \.element) { index, title in
                Button { search.submit(title, modifiers: NSEvent.modifierFlags) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WikiTheme.secondary)
                        Text(title)
                            .font(WikiTheme.interface(interfaceFamily, size: Self.textSize))
                            .foregroundStyle(WikiTheme.foreground)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .frame(height: Self.rowHeight)
                    .background(index == search.highlighted ? WikiTheme.wash.opacity(0.08) : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { if $0 { search.highlighted = index } }
            }
        }
        .padding(.vertical, 6)
        .padding(.bottom, 4)
    }

    /// Titles starting with the query, once typing pauses.
    private func loadSuggestions() async {
        let term = search.query.trimmingCharacters(in: .whitespaces)
        guard search.expanded, !term.isEmpty else {
            search.suggestions = []
            return
        }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let titles = (try? await WikipediaClient.suggestions(for: term)) ?? []
        guard !Task.isCancelled, search.expanded else { return }
        search.suggestions = titles
        search.highlighted = nil
    }
}
