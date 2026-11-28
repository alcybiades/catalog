import SwiftUI
import AppKit

/// The assistant: a header, the conversation, and a growing glass input.
/// It floats above the page's corner or docks as the right sidebar (with
/// its header on the tab row); dragging the header moves between the two.
struct AgentPanel: View {
    enum Style { case floating, docked }

    /// What the panel asks of its window.
    struct Actions {
        /// Minimizes the floating panel, or hides the sidebar.
        var close: () -> Void
        /// Docks the floating panel, or floats the sidebar.
        var toggleDocked: () -> Void
        var dragChanged: () -> Void
        var dragEnded: () -> Void
    }

    @Bindable var session: AgentSession
    let style: Style
    let actions: Actions

    @AppStorage(WikiTheme.bodyFontKey, store: AppState.defaults) private var bodyFamily = WikiTheme.defaultBodyFamily
    @FocusState private var focused: Bool
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var followsOutput = true
    @State private var userScrolling = false

    private var font: ReaderFont { ReaderFont(family: bodyFamily, size: 17) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(WikiTheme.hairline).frame(height: 1)
            if session.items.isEmpty {
                emptyState
            } else {
                transcript
            }
            input
        }
        .background {
            if style == .docked {
                HStack(spacing: 0) {
                    Rectangle().fill(WikiTheme.wash.opacity(0.07)).frame(width: 1)
                    WikiTheme.sidebarFill
                }
                .ignoresSafeArea()
            }
        }
        .onExitCommand { if style == .floating { actions.close() } }
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
        .onChange(of: session.focusRequest) { if session.activeStyle == style { focused = true } }
        .onAppear {
            if session.activeStyle == style { focused = true }
            AgentAccounts.shared.refresh()
        }
        .environment(\.openURL, OpenURLAction { url in
            if let destination = WikiLink.destination(of: url) {
                session.openArticle?(destination.title, .current)
                return .handled
            }
            return .systemAction
        })
    }

    // MARK: Header

    /// Dragging anywhere on the header (the title included) moves the
    /// panel between floating and docked.
    private var header: some View {
        HStack(spacing: 8) {
            conversationTitle
            Spacer(minLength: 0)
            iconButton("square.and.pencil", help: "New conversation") {
                withAnimation(.snappy) { session.newConversation() }
            }
            if style == .floating {
                iconButton("sidebar.right", help: "Dock to the Side", action: actions.toggleDocked)
            } else {
                iconButton("rectangle.inset.bottomright.filled", help: "Float", action: actions.toggleDocked)
                iconButton("sidebar.right", help: "Hide Assistant (⌘J)", action: actions.close)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 31)
        .padding(.top, style == .docked ? TabBarView.cornerPadding : 12)
        .padding(.bottom, 8)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { _ in actions.dragChanged() }
            .onEnded { _ in actions.dragEnded() })
    }

    /// The conversation's title; clicking it lists this window's
    /// conversations. A menu here would swallow the header drag, so the
    /// list is an AppKit menu popped up on click.
    private var conversationTitle: some View {
        titleLabel
            .onTapGesture(perform: showConversations)
            .help("Conversations")
    }

    private func showConversations() {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("New Conversation", symbol: "square.and.pencil") { session.newConversation() })
        menu.addItem(.separator())
        for conversation in session.conversations {
            let item = ActionMenuItem(conversation.title + " · " + conversation.backend.label,
                                      symbol: conversation.backend.symbol) { session.select(conversation) }
            item.state = conversation === session.current ? .on : .off
            menu.addItem(item)
        }
        if session.conversations.count > 1 {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Close Conversation", symbol: "xmark") { session.close(session.current) })
        }
        let mouse = NSEvent.mouseLocation
        menu.popUp(positioning: nil, at: NSPoint(x: mouse.x - 12, y: mouse.y - 14), in: nil)
    }

    private var titleLabel: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(session.current.items.isEmpty ? "Assistant" : session.current.title)
                    .font(WikiTheme.interface(size: 13, weight: .semibold))
                    .foregroundStyle(WikiTheme.heading)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(WikiTheme.secondary)
            }
            Text(session.contextLabel.isEmpty ? (session.workingDirectory.path as NSString).abbreviatingWithTildeInPath
                 : session.contextLabel)
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .contentShape(Rectangle())
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(WikiTheme.secondary)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Text("How can I help?")
                .font(font.scaled(1.15))
                .foregroundStyle(WikiTheme.heading)
            if let notice = accountNotice { notice }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Shown when the chosen model needs installing or signing in.
    private var accountNotice: AnyView? {
        let accounts = AgentAccounts.shared
        let (name, status, isClaude): (String, AgentAccounts.Status, Bool)
        switch session.backend {
        case .claudeCode: (name, status, isClaude) = ("Claude", accounts.claude, true)
        case .codex: (name, status, isClaude) = ("Codex", accounts.codex, false)
        case .claudeAPI:
            guard !APIKeyStore.isConfigured else { return nil }
            return AnyView(NoticeCard(text: "Add an Anthropic API key in Settings (⌘,) to use the Claude API.",
                                      action: "Open Settings…") {
                NSApp.sendAction(#selector(AppDelegate.openSettings(_:)), to: nil, from: nil)
            })
        case .apple:
            guard let reason = AppleAssistant.unavailableReason else { return nil }
            return AnyView(NoticeCard(text: reason, action: nil) {})
        }
        switch status {
        case .ready, .checking: return nil
        case .notInstalled:
            return AnyView(NoticeCard(text: "\(name == "Claude" ? "Claude Code" : "Codex") isn’t installed on this Mac. Install it, then sign in with your \(name == "Claude" ? "Claude" : "ChatGPT") subscription.",
                                      action: "Get \(name == "Claude" ? "Claude Code" : "Codex")…") {
                NSWorkspace.shared.open(AgentAccounts.installPage(claude: isClaude))
            })
        case .signedOut:
            return AnyView(NoticeCard(text: "Sign in with your \(name == "Claude" ? "Claude" : "ChatGPT") subscription to use \(name) here.",
                                      action: "Sign In to \(name)…") {
                AgentAccounts.shared.signIn(claude: isClaude)
            })
        }
    }

    // MARK: Transcript

    /// Changes whenever the transcript gets taller while the agent works.
    private var transcriptGrowth: [Int] {
        let last = session.items.last
        return [session.items.count, last?.text.count ?? 0, last.map { $0.status == .running ? 1 : 0 } ?? 0,
                session.isResponding ? 1 : 0]
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(session.items) { item in
                    ItemView(item: item, font: font, openFile: { session.openFile?($0) }, openMedia: openMedia)
                        .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
                }
                if session.isResponding, session.items.last?.kind != .assistant || session.items.last?.text.isEmpty == true,
                   session.items.last?.status != .running {
                    TypingIndicator()
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // Follow streaming output while the reader is at the bottom; scrolling
        // up to read pauses it, and coming back down (or sending) resumes it.
        .onScrollPhaseChange { _, phase in userScrolling = phase != .idle && phase != .animating }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentSize.height - geometry.visibleRect.maxY
        } action: { _, distance in
            if userScrolling { followsOutput = distance < 40 }
        }
        .onChange(of: transcriptGrowth) {
            guard followsOutput else { return }
            scrollPosition.scrollTo(edge: .bottom)
        }
        .onChange(of: session.items.count) { old, new in
            if new > old, session.items.last?.kind == .user { followsOutput = true }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .animation(.snappy, value: session.items.count)
    }

    /// The lightbox over this window, stepping through all the
    /// conversation's media.
    private func openMedia(_ media: AgentMedia) {
        AgentLightbox.show(session.items.flatMap(\.media), at: media, over: NSApp.keyWindow ?? NSApp.mainWindow)
    }

    // MARK: Input

    private var input: some View {
        // Floating, the footer row shares the corner with the minimize
        // button, so give the field more room above them.
        VStack(alignment: .leading, spacing: style == .floating ? 14 : 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask, or ask for changes…", text: $session.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(font.scaled(0.86))
                    .foregroundStyle(WikiTheme.foreground)
                    .lineLimit(1...8)
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .focused($focused)
                    .onSubmit(send)
                    .padding(.vertical, 8)
                    .frame(minHeight: Self.inputRowHeight)
                // As tall as one line of the field: centered beside a
                // single line, beside the last line once it grows.
                sendButton
                    .frame(height: Self.inputRowHeight)
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .background { inputBackground }
            .animation(.easeOut(duration: 0.15), value: focused)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            HStack(spacing: 6) {
                ModelPicker(session: session)
                Spacer(minLength: 4)
            }
            .font(WikiTheme.interface(size: 10.5))
            .foregroundStyle(WikiTheme.dim)
            .padding(.horizontal, 8)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        // Floating, the footer row sits level with the minimize button.
        .padding(.bottom, style == .floating ? 19 : 12)
        .overlay(alignment: .bottomTrailing) {
            if style == .floating { minimizeButton }
        }
    }

    private static let inputRowHeight: CGFloat = 34

    /// Floating, the field is glass over the panel; docked, a soft wash
    /// with a focus ring.
    @ViewBuilder
    private var inputBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        if style == .floating {
            // A faint wash keeps the field's edge visible where the
            // glass has little beneath it to bend.
            shape.fill(WikiTheme.wash.opacity(0.04)).glassEffect(.regular.interactive(), in: shape)
        } else {
            shape.fill(WikiTheme.wash.opacity(focused ? 0.08 : 0.05))
                .overlay(shape.strokeBorder(focused ? WikiTheme.foreground.opacity(0.35) : WikiTheme.hairline, lineWidth: 1))
        }
    }

    /// In the panel's lower-right corner, centered where the assistant
    /// button was, so opening and minimizing can be clicked in one spot.
    private var minimizeButton: some View {
        iconButton("arrow.down.right.and.arrow.up.left", help: "Minimize (⌘J)", action: actions.close)
            .padding((ChatDock.size - 30) / 2)
    }

    /// A solid circle in the theme's send color.
    @ViewBuilder
    private var sendButton: some View {
        let canSend = !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if session.isResponding {
            Button(action: session.stop) {
                sendCircle("stop.fill", size: 10, active: true)
            }
            .buttonStyle(.plain)
            .help("Stop")
        } else {
            Button(action: send) {
                sendCircle("arrow.up", size: 13, active: canSend)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help("Send")
        }
    }

    private func sendCircle(_ symbol: String, size: CGFloat, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(active ? WikiTheme.sendGlyph : WikiTheme.secondary)
            .frame(width: 26, height: 26)
            .background(active ? WikiTheme.send : WikiTheme.wash.opacity(0.12), in: Circle())
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.12), value: active)
    }

    private func send() {
        let text = session.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !session.isResponding else { return }
        session.draft = ""
        session.send(text)
    }
}

// MARK: - Items

private struct ItemView: View {
    let item: AgentConversation.Item
    let font: ReaderFont
    let openFile: (URL) -> Void
    let openMedia: (AgentMedia) -> Void

    var body: some View {
        if item.media.isEmpty {
            content
        } else {
            VStack(alignment: .leading, spacing: 8) {
                content
                AgentMediaStrip(media: item.media, open: openMedia)
                    .padding(.leading, item.kind == .tool ? 4 : 0)
            }
        }
    }

    /// Replies show their images below the text instead of as Markdown.
    private var text: String {
        item.kind == .assistant && !item.media.isEmpty ? AgentMediaParser.strippingImages(item.text) : item.text
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 4) {
                if let detail = item.detail {
                    Label(detail, systemImage: "paperclip")
                        .font(WikiTheme.interface(size: 10.5))
                        .foregroundStyle(WikiTheme.dim)
                        .lineLimit(1)
                }
                Text(item.text)
                    .font(font.scaled(0.86))
                    .foregroundStyle(WikiTheme.bubbleText)
                    .lineSpacing(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(WikiTheme.bubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 28)
        case .assistant where text.isEmpty:
            EmptyView()
        case .assistant where MarkdownBlocks.hasTable(text):
            // Replies with Markdown tables show them as grids.
            MarkdownWithTables(markdown: text, font: font, styled: Self.styled)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.text, forType: .string)
                    }
                }
        case .assistant:
            Text(Self.styled(text))
                .font(font.scaled(0.9))
                .foregroundStyle(WikiTheme.foreground)
                .tint(WikiTheme.link)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.text, forType: .string)
                    }
                }
        case .tool:
            ToolRow(item: item, openFile: openFile)
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle")
                .font(WikiTheme.interface(size: 12.5))
                .foregroundStyle(WikiTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Light Markdown in the editor's colors: bold white, italics lavender, code amber.
    static func styled(_ markdown: String) -> AttributedString {
        // Inline-only parsing keeps line breaks; draw list markers as bullets.
        let source = markdown.replacingOccurrences(of: #"(?m)^(\s*)[*+-] (?=\S)"#, with: "$1• ", options: .regularExpression)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        var text = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        var searchStart = text.startIndex
        while let range = text[searchStart...].range(of: "• ") {
            text[range].foregroundColor = WikiTheme.listMarker
            searchStart = range.upperBound
        }
        for run in text.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.stronglyEmphasized) { text[run.range].foregroundColor = WikiTheme.bold }
            else if intent.contains(.emphasized) { text[run.range].foregroundColor = WikiTheme.italic }
            if intent.contains(.code) { text[run.range].foregroundColor = WikiTheme.inlineCode }
        }
        return text
    }
}

/// A file or search step: what the assistant did, and a way to open it.
private struct ToolRow: View {
    let item: AgentConversation.Item
    let openFile: (URL) -> Void

    private var icon: String {
        switch item.status {
        case .running: return "circle.dotted"
        case .failed: return "exclamationmark.circle"
        case .done:
            if item.text.hasPrefix("Created") || item.text.hasPrefix("Rewrote") || item.text.hasPrefix("Edited") { return "pencil.circle" }
            if item.text.hasPrefix("Moved") { return "arrow.right.circle" }
            if !item.media.isEmpty { return "photo.circle" }
            return "checkmark.circle"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(item.status == .failed ? WikiTheme.danger : WikiTheme.code)
                .symbolEffect(.rotate, options: .repeating, isActive: item.status == .running)
            Text(item.text)
                .font(WikiTheme.interface(size: 12))
                .foregroundStyle(WikiTheme.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let url = item.url, item.status == .done {
                Button("Open") { openFile(url) }
                    .buttonStyle(.plain)
                    .font(WikiTheme.interface(size: 11.5, weight: .semibold))
                    .foregroundStyle(WikiTheme.link)
                    .help(url.path)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(WikiTheme.wash.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(WikiTheme.hairline, lineWidth: 1))
        .help(item.detail ?? item.text)
    }
}

private struct TypingIndicator: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(WikiTheme.secondary)
            .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
            .frame(height: 22)
            .accessibilityLabel("Thinking")
    }
}

/// The model menu at the bottom of the panel: Claude and Codex through the
/// user's subscriptions, the Claude API with a key, and Apple Intelligence.
private struct ModelPicker: View {
    let session: AgentSession

    var body: some View {
        let accounts = AgentAccounts.shared
        Menu {
            Section("Claude · your subscription") {
                ForEach(AgentBackend.claudeCodeModels, id: \.id) { model in
                    option(.claudeCode(model: model.id), title: "Claude " + model.label, enabled: accounts.claude.isReady)
                }
                accountAction(accounts.claude, claude: true)
            }
            Section("Codex · your ChatGPT subscription") {
                if accounts.codexModels.isEmpty, accounts.codex.isReady {
                    Text("Loading models…")
                }
                ForEach(accounts.codexModels, id: \.id) { model in
                    option(.codex(model: model.id), title: model.name, enabled: accounts.codex.isReady)
                }
                accountAction(accounts.codex, claude: false)
            }
            Section("Other") {
                option(.claudeAPI, title: "Claude API · Opus 5.5" + (APIKeyStore.isConfigured ? "" : " (needs a key)"), enabled: true)
                option(.apple, title: "Apple Intelligence · read-only", enabled: AppleAssistant.unavailableReason == nil)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: session.backend.symbol)
                Text(session.backend.label).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(WikiTheme.secondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Choose the model")
    }

    private func option(_ backend: AgentBackend, title: String, enabled: Bool) -> some View {
        Button {
            session.choose(backend)
        } label: {
            if backend == session.backend { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
        .disabled(!enabled)
    }

    @ViewBuilder
    private func accountAction(_ status: AgentAccounts.Status, claude: Bool) -> some View {
        let name = claude ? "Claude" : "Codex"
        switch status {
        case .checking:
            Text("Checking \(name)…")
        case .notInstalled:
            Button("Get \(claude ? "Claude Code" : "Codex")…") { NSWorkspace.shared.open(AgentAccounts.installPage(claude: claude)) }
        case .signedOut:
            Button("Sign In to \(name)…") { AgentAccounts.shared.signIn(claude: claude) }
        case .ready:
            EmptyView()
        }
    }
}

/// A short message with an optional action, in the empty conversation.
private struct NoticeCard: View {
    let text: String
    let action: String?
    let perform: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "person.crop.circle.badge.exclamationmark")
                .font(WikiTheme.interface(size: 12.5))
                .foregroundStyle(WikiTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action, action: perform)
                    .buttonStyle(.glassPill)
                    .font(WikiTheme.interface(size: 12.5))
            }
        }
        .padding(12)
        .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WikiTheme.hairline, lineWidth: 1))
    }
}

/// A menu item that runs a closure.
private final class ActionMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, symbol: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { perform() }
}
