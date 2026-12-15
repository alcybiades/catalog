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
    /// Where the chat list hangs.
    @State private var titleAnchor = ViewAnchor.Reference()
    /// Where the agent picker hangs.
    @State private var avatarAnchor = ViewAnchor.Reference()
    /// The highlighted @-completion.
    @State private var completionIndex = 0
    /// The draft Escape dismissed completions at; they return once it changes.
    @State private var dismissedCompletion: String?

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
    /// panel between floating and docked. Left: the chat's title; center:
    /// its agents; right: the buttons.
    private var header: some View {
        HeaderLayout(centered: session.workspaceRoot != nil) {
            conversationTitle
            AgentAvatarSlot(session: session, anchor: avatarAnchor, onTap: onAvatarTap)
            HStack(spacing: 8) {
                iconButton("square.and.pencil", help: "New Session") {
                    withAnimation(.snappy) { session.newConversation() }
                }
                if style == .floating {
                    iconButton("sidebar.right", help: "Dock to the Side", action: actions.toggleDocked)
                } else {
                    iconButton("rectangle.inset.bottomright.filled", help: "Float", action: actions.toggleDocked)
                    iconButton("sidebar.right", help: "Hide Assistant (⌘J)", action: actions.close)
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 31)
        .padding(.top, style == .docked ? TabBarView.cornerPadding : 12)
        .padding(.bottom, 8)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { _ in
                ChatListPopover.dismiss()
                actions.dragChanged()
            }
            .onEnded { _ in actions.dragEnded() })
        .onChange(of: session.chatListRequest) {
            if session.activeStyle == style { showChatList() }
        }
        .onChange(of: session.agentPickerRequest) {
            if session.activeStyle == style { onAvatarTap() }
        }
    }

    /// Opens the agent picker under the avatars.
    private func onAvatarTap() {
        ChatListPopover.dismiss()
        guard let anchor = avatarAnchor.view else { return }
        AgentPicker.toggle(session: session, anchor: anchor)
    }

    /// The chat's title; clicking it lists the chats. A SwiftUI menu or
    /// popover here would swallow the header drag, so the list is a child
    /// window opened on click.
    private var conversationTitle: some View {
        titleLabel
            .background(ViewAnchor(reference: titleAnchor))
            .onTapGesture(perform: showChatList)
            .help("Show Sessions")
    }

    private func showChatList() {
        guard let anchor = titleAnchor.view else { return }
        ChatListPopover.toggle(session: session, anchor: anchor)
    }

    /// The chat's title; below it the open tab, or, in a chat with agents,
    /// their names (unless the title already is them).
    private var titleLabel: some View {
        let chat = session.current
        let names = chat.participants.isEmpty || chat.title == chat.participantNames ? nil
            : chat.participants.map(chat.name(of:)).joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(chat.isBlank ? "Assistant" : chat.title)
                    .font(WikiTheme.interface(size: 13, weight: .semibold))
                    .foregroundStyle(WikiTheme.heading)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(WikiTheme.secondary)
            }
            Text(names ?? (session.contextLabel.isEmpty ? (session.workingDirectory.path as NSString).abbreviatingWithTildeInPath
                 : session.contextLabel))
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .lineLimit(1)
                .truncationMode(names == nil ? .middle : .tail)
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
        let agents = session.current.liveParticipants
        return VStack(spacing: 14) {
            Spacer(minLength: 0)
            if !agents.isEmpty {
                AgentAvatarStack(profiles: agents, size: 44)
            }
            Text(agents.isEmpty ? "How can I help?" : "Chat with \(AgentConversation.list(agents.map(\.name)))")
                .font(font.scaled(1.15))
                .foregroundStyle(WikiTheme.heading)
                .multilineTextAlignment(.center)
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

    /// Changes whenever the transcript gets taller while the agents work.
    private var transcriptGrowth: [Int] {
        let items = session.items
        return [items.count, items.reduce(0) { $0 + $1.text.count }, items.filter { $0.status == .running }.count,
                session.isResponding ? 1 : 0, session.current.runningAgents.count]
    }

    /// The items to show, each with whether it starts a run by one agent
    /// (which gets the agent's name above it, like a group chat).
    private var rows: [(item: AgentConversation.Item, startsGroup: Bool)] {
        var previous: AgentConversation.Item?
        return session.items.compactMap { item in
            guard !item.isPass else { return nil }
            defer { previous = item }
            return (item, item.author != nil && (previous?.author != item.author || previous?.kind == .user))
        }
    }

    /// Whether a thread's latest step leaves nothing visibly moving, so it shows a typing indicator.
    private func isWaiting(_ thread: AgentThread) -> Bool {
        guard thread.isRunning else { return false }
        guard let id = thread.activeItem, let item = session.items.first(where: { $0.id == id }) else { return true }
        return item.kind == .assistant ? item.isPass || item.text.isEmpty : item.status != .running
    }

    private var transcript: some View {
        let chat = session.current
        let mentions = (chat.roster?.agents ?? []).map { ($0.id, $0.name) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(rows, id: \.item.id) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        if row.startsGroup, let author = row.item.author {
                            AuthorLabel(profile: chat.profile(author), name: chat.name(of: author))
                        }
                        ItemView(item: row.item, font: font, mentions: mentions, openFile: { session.openFile?($0) }, openMedia: openMedia,
                                 resolvePermission: { [weak chat] in chat?.resolvePermission(row.item.id, $0) })
                    }
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
                }
                // The generic assistant, or a staged transcript.
                if isWaiting(chat.generic) || chat.isResponding && !chat.generic.isRunning && chat.runningAgents.isEmpty {
                    TypingIndicator(profile: nil)
                }
                ForEach(chat.participants.filter { chat.threads[$0].map(isWaiting) == true }, id: \.self) { agent in
                    TypingIndicator(profile: chat.profile(agent))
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
        // Sending (from any window or path) jumps to the bottom and follows
        // again. Its own task: in the growth handler, which can run first,
        // the flag would still say the reader is scrolled up. The jump
        // repeats for a moment, since the bottom moves while the rows it
        // brings into view are measured (the stack is lazy) and the new
        // message animates in.
        .task(id: session.items.last(where: { $0.kind == .user })?.id) {
            followsOutput = true
            for _ in 0..<6 {
                guard !userScrolling, !Task.isCancelled else { return }
                jumpToBottom()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .animation(.snappy, value: session.items.count)
    }

    /// At once: an animated scroll aims at a bottom that is still moving.
    private func jumpToBottom() {
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { scrollPosition.scrollTo(edge: .bottom) }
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
                TextField(placeholder, text: $session.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(font.scaled(0.86))
                    .foregroundStyle(WikiTheme.foreground)
                    .lineLimit(1...8)
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .focused($focused)
                    .onSubmit(send)
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, .tab, .escape], action: completionKey)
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
            // Above the field, over the transcript, without moving it.
            .overlay(alignment: .topLeading) {
                let names = completions
                if !names.isEmpty {
                    Color.clear.frame(width: 0, height: 0)
                        .overlay(alignment: .bottomLeading) { completionList(names).padding(.bottom, 6) }
                }
            }
            .onChange(of: session.draft) { completionIndex = 0 }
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

    /// Who the message goes to.
    private var placeholder: String {
        let agents = session.current.liveParticipants
        switch agents.count {
        case 0: return "Ask, or ask for changes…"
        case 1: return "Message \(agents[0].name)…"
        default: return "Message the group…"
        }
    }

    // MARK: @ completion

    /// The chat's agents whose names complete the "@" being typed, unless
    /// Escape dismissed them for this draft.
    private var completions: [String] {
        guard session.draft != dismissedCompletion, let partial = AgentMentions.partial(in: session.draft) else { return [] }
        return Array(AgentMentions.completions(for: partial.query, among: session.current.liveParticipants.map(\.name)).prefix(6))
    }

    /// Arrows move through the completions, Return or Tab takes one, Escape hides them.
    private func completionKey(_ press: KeyPress) -> KeyPress.Result {
        let names = completions
        guard !names.isEmpty else { return .ignored }
        switch press.key {
        case .upArrow: completionIndex = (completionIndex + names.count - 1) % names.count
        case .downArrow: completionIndex = (completionIndex + 1) % names.count
        case .escape: dismissedCompletion = session.draft
        default: session.draft = AgentMentions.completing(session.draft, with: names[min(completionIndex, names.count - 1)])
        }
        return .handled
    }

    private func completionList(_ names: [String]) -> some View {
        let chat = session.current
        return VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(names.enumerated()), id: \.element) { index, name in
                Button {
                    session.draft = AgentMentions.completing(session.draft, with: name)
                    focused = true
                } label: {
                    HStack(spacing: 8) {
                        AgentFace(profile: chat.liveParticipants.first { $0.name == name }, size: 20)
                        Text(name)
                            .font(WikiTheme.interface(size: 13, weight: .medium))
                            .foregroundStyle(WikiTheme.foreground)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(index == min(completionIndex, names.count - 1) ? WikiTheme.wash.opacity(0.1) : .clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(width: 220)
        .background(WikiTheme.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(WikiTheme.wash.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
    }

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

    /// A solid circle in the theme's send color. While replies run, Stop
    /// stays, and Send joins it once there's a message, which interrupts
    /// the replies it's for.
    private var sendButton: some View {
        let canSend = !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            if session.isResponding {
                Button(action: session.stop) {
                    sendCircle("stop.fill", size: 10, active: !canSend)
                }
                .buttonStyle(.plain)
                .help("Stop")
            }
            if !session.isResponding || canSend {
                Button(action: send) {
                    sendCircle("arrow.up", size: 13, active: canSend)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send")
            }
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
        guard !text.isEmpty else { return }
        session.draft = ""
        session.send(text)
    }
}

// MARK: - Items

private struct ItemView: View {
    let item: AgentConversation.Item
    let font: ReaderFont
    /// The workspace's agents, whose @mentions show in bold.
    let mentions: [(id: UUID, name: String)]
    let openFile: (URL) -> Void
    let openMedia: (AgentMedia) -> Void
    /// Answers a permission card.
    var resolvePermission: (PermissionAnswer) -> Void = { _ in }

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
                Text(Self.highlightingMentions(AttributedString(item.text), mentions: mentions, color: nil))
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
            MarkdownWithTables(markdown: text, font: font) { [mentions] in Self.styled($0, mentions: mentions) }
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.text, forType: .string)
                    }
                }
        case .assistant:
            Text(Self.styled(text, mentions: mentions))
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
        case .permission:
            if let ask = item.permission {
                PermissionCard(item: item, ask: ask, resolve: resolvePermission)
            } else {
                ToolRow(item: item, openFile: openFile)
            }
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle")
                .font(WikiTheme.interface(size: 12.5))
                .foregroundStyle(WikiTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Light Markdown in the editor's colors: bold white, italics lavender,
    /// code amber, and @mentions of agents bold in the link color.
    static func styled(_ markdown: String, mentions: [(id: UUID, name: String)] = []) -> AttributedString {
        // Inline-only parsing keeps line breaks; draw list markers as bullets,
        // and task items as (read-only) boxes, checked ones struck through.
        let source = markdown
            .replacingOccurrences(of: #"(?m)^(\s*)(?:[*+-]|\d+[.)]) \[ \] (?=\S)"#, with: "$1\(Self.openBox) ", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^(\s*)(?:[*+-]|\d+[.)]) \[[xX]\] (?=\S)"#, with: "$1\(Self.checkedBox) ", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^(\s*)[*+-] (?=\S)"#, with: "$1• ", options: .regularExpression)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        var text = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        for run in text.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.stronglyEmphasized) { text[run.range].foregroundColor = WikiTheme.bold }
            else if intent.contains(.emphasized) { text[run.range].foregroundColor = WikiTheme.italic }
            if intent.contains(.code) { text[run.range].foregroundColor = WikiTheme.inlineCode }
        }
        for marker in ["• ", "\(Self.openBox) ", "\(Self.checkedBox) "] {
            var searchStart = text.startIndex
            while let range = text[searchStart...].range(of: marker) {
                text[range].foregroundColor = WikiTheme.listMarker
                searchStart = range.upperBound
                guard marker.hasPrefix(Self.checkedBox) else { continue }
                let lineEnd = text[searchStart...].range(of: "\n")?.lowerBound ?? text.endIndex
                text[searchStart..<lineEnd].strikethroughStyle = .single
                text[searchStart..<lineEnd].foregroundColor = WikiTheme.dim
            }
        }
        return highlightingMentions(text, mentions: mentions, color: WikiTheme.link)
    }

    /// Task boxes, in text presentation (not emoji).
    static let openBox = "\u{2610}\u{FE0E}"
    static let checkedBox = "\u{2611}\u{FE0E}"

    /// Bolds each @Name of an agent (in `color`, if given).
    static func highlightingMentions(_ text: AttributedString, mentions: [(id: UUID, name: String)], color: Color?) -> AttributedString {
        guard !mentions.isEmpty else { return text }
        var text = text
        let plain = String(text.characters)
        for match in AgentMentions.matches(in: plain, among: mentions) {
            let start = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: match.range.lowerBound))
            let end = text.characters.index(start, offsetBy: plain.distance(from: match.range.lowerBound, to: match.range.upperBound))
            text[start..<end].inlinePresentationIntent = .stronglyEmphasized
            if let color { text[start..<end].foregroundColor = color }
        }
        return text
    }
}

/// An agent's picture and name above its run of messages.
private struct AuthorLabel: View {
    let profile: AgentProfile?
    let name: String

    var body: some View {
        HStack(spacing: 7) {
            AgentFace(profile: profile, size: 20)
            Text(name)
                .font(WikiTheme.interface(size: 12, weight: .semibold))
                .foregroundStyle(profile == nil ? WikiTheme.secondary : WikiTheme.heading)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// An agent's avatar, or a placeholder for one removed from the workspace.
private struct AgentFace: View {
    let profile: AgentProfile?
    let size: CGFloat

    var body: some View {
        if let profile {
            AgentAvatarView(profile: profile, size: size)
        } else {
            Image(systemName: "person.fill")
                .font(.system(size: size * 0.5))
                .foregroundStyle(WikiTheme.dim)
                .frame(width: size, height: size)
                .background(WikiTheme.wash.opacity(0.09), in: Circle())
        }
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

/// Animated dots while a reply is coming; an agent's carry its avatar.
private struct TypingIndicator: View {
    let profile: AgentProfile?

    var body: some View {
        HStack(spacing: 7) {
            if let profile { AgentAvatarView(profile: profile, size: 20) }
            Image(systemName: "ellipsis")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(WikiTheme.secondary)
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
                .frame(height: 22)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.map { "\($0.name) is thinking" } ?? "Thinking")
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
