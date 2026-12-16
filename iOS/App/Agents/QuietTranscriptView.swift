import SwiftUI
import CatalogCore

// The quiet chat's transcript (docs/ios-agents.md, "Quiet chat"): laid out
// like a Messages group chat. The person's messages are bubbles on the
// right; each agent's run of messages sits beside its avatar, its name
// small above the run in a group. A working agent shows only a small typing
// indicator in the slot its next message will land in, with a short dim
// caption saying what it's doing. Tool calls, commands and output never
// show inline: tapping the agent's avatar (or "Show Work" in its menu)
// opens the details sheet, the only place technical detail lives.

/// What the details sheet shows: a running turn, a finished run's work, or the crowd.
enum WorkTarget: Identifiable, Hashable {
    case live(String)
    case finished([UUID])
    case crowd

    var id: String {
        switch self {
        case .live(let key): "live-\(key)"
        case .finished(let ids): "done-" + ids.map(\.uuidString).joined(separator: ",")
        case .crowd: "crowd"
        }
    }
}

/// One thing in an agent's run.
struct RunEntry: Identifiable {
    enum Content {
        case message(ChatItem)
        case card(ChatItem)
        case failure(ChatItem)
        case status(ChatThread)
    }
    let content: Content
    let id: String
    /// The key that keeps a run's identity when its status gives way to its message.
    let turnKey: String

    @MainActor init(_ content: Content) {
        self.content = content
        switch content {
        case .message(let item), .card(let item), .failure(let item):
            id = item.id.uuidString
            turnKey = (item.turn ?? item.id).uuidString
        case .status(let thread):
            id = "status-\(thread.key)"
            turnKey = thread.turnID?.uuidString ?? thread.key
        }
    }
}

struct TranscriptBlock: Identifiable {
    enum Kind {
        case user([ChatItem])
        case run(author: UUID?, entries: [RunEntry])
        case crowd([ChatThread])
    }
    var id: String
    var kind: Kind
}

extension ChatSession {
    /// The transcript as blocks: the person's runs, agents' runs (with their
    /// status indicators in the slot their next message lands in), and the
    /// crowd indicator when three or more agents work at once.
    func transcriptBlocks() -> (blocks: [TranscriptBlock], work: [UUID: [UUID]]) {
        let (byID, layout) = quietLayout()
        var blocks: [(base: String, kind: TranscriptBlock.Kind)] = []

        func add(_ entry: RunEntry, author: UUID?) {
            if case .run(let runAuthor, var entries) = blocks.last?.kind, runAuthor == author {
                entries.append(entry)
                blocks[blocks.count - 1].kind = .run(author: author, entries: entries)
            } else {
                blocks.append((entry.turnKey, .run(author: author, entries: [entry])))
            }
        }

        for id in layout.rows {
            guard let item = byID[id] else { continue }
            switch item.kind {
            case .user:
                if case .user(var items) = blocks.last?.kind {
                    items.append(item)
                    blocks[blocks.count - 1].kind = .user(items)
                } else {
                    blocks.append((item.id.uuidString, .user([item])))
                }
            case .assistant: add(RunEntry(.message(item)), author: item.author)
            case .permission: add(RunEntry(.card(item)), author: item.author)
            case .error: add(RunEntry(.failure(item)), author: item.author)
            case .tool, .note: break
            }
        }

        let crowdMembers = workingThreads.filter { waitingCard(for: $0) == nil }
        if CrowdLine.collapses(crowdMembers.count) {
            blocks.append(("crowd", .crowd(crowdMembers)))
        } else {
            for thread in workingThreads where showsStatus(thread) {
                add(RunEntry(.status(thread)), author: thread.agentID)
            }
        }

        // Identities stay put as a status gives way to its message.
        var seen: [String: Int] = [:]
        let result = blocks.map { block -> TranscriptBlock in
            let count = seen[block.base, default: 0]
            seen[block.base] = count + 1
            return TranscriptBlock(id: count == 0 ? block.base : "\(block.base)#\(count)", kind: block.kind)
        }
        return (result, layout.work)
    }
}

struct QuietTranscriptView: View {
    let session: ChatSession
    let onOpen: (String) -> Void
    let onShowWork: (WorkTarget) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var announcements = AnnouncementThrottle()

    private var roster: [AgentProfile] { model.chats.agents }

    var body: some View {
        let (blocks, work) = session.transcriptBlocks()
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(blocks) { block in
                switch block.kind {
                case .user(let items):
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(items) { item in
                            UserMessageView(item: item, onOpen: onOpen)
                                .transition(insertion)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                case .run(let author, let entries):
                    AgentRunView(author: author, entries: entries, session: session, work: work,
                                 onOpen: onOpen, onShowWork: onShowWork)
                        .transition(.opacity)
                case .crowd(let threads):
                    CrowdIndicator(threads: threads, session: session) { onShowWork(.crowd) }
                        .transition(.opacity)
                }
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.42, bounce: 0.12), value: signature(blocks))
        .onChange(of: spokenStatus) { _, text in announce(text) }
    }

    private var insertion: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing))
    }

    /// Changes when rows come or go (not as text streams), so only those animate.
    private func signature(_ blocks: [TranscriptBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            switch block.kind {
            case .user(let items): [block.id] + items.map(\.id.uuidString)
            case .run(_, let entries): [block.id] + entries.map(\.id)
            case .crowd(let threads): [block.id] + threads.map(\.key)
            }
        }
    }

    /// What VoiceOver hears about the working agents.
    private var spokenStatus: String {
        session.workingThreads.map { thread in
            ActivityHeadline.spoken(name: thread.agentID.map { session.name(of: $0, in: roster) } ?? "Claude", headline: thread.headline)
        }.joined(separator: ". ")
    }

    private func announce(_ text: String) {
        guard !text.isEmpty, UIAccessibility.isVoiceOverRunning, announcements.shouldAnnounce(text, at: Date()) else { return }
        AccessibilityNotification.Announcement(text).post()
    }
}

// MARK: - Runs

struct UserMessageView: View {
    let item: ChatItem
    let onOpen: (String) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !item.attachments.isEmpty {
                AttachmentStrip(attachments: item.attachments, onRemove: nil, onOpen: onOpen).frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !item.text.isEmpty {
                HStack {
                    Spacer(minLength: 48)
                    Text(item.text)
                        .font(theme.body(.body))
                        .foregroundStyle(theme.bubbleText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("chat.user")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

extension AppTheme {
    /// Agents' bubbles: a quiet tint of the theme's wash, a touch firmer over the glass themes' wallpaper.
    var agentBubble: Color {
        Color(palette.wash.opacity(palette.isDark ? (isGlass ? 0.13 : 0.10) : (isGlass ? 0.10 : 0.06)))
    }
}

/// One agent's run: avatar beside it (at the bottom, as in Messages), name
/// small above it in a group, then its messages, card, failure note or
/// status indicator.
struct AgentRunView: View {
    let author: UUID?
    let entries: [RunEntry]
    let session: ChatSession
    let work: [UUID: [UUID]]
    let onOpen: (String) -> Void
    let onShowWork: (WorkTarget) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 28

    private var name: String { author.map { session.name(of: $0, in: model.chats.agents) } ?? "Claude" }

    private var target: WorkTarget {
        for entry in entries { if case .status(let thread) = entry.content { return .live(thread.key) } }
        return .finished(entries.compactMap { if case .message(let item) = $0.content { item.id } else { nil } })
    }

    private var hasWork: Bool {
        entries.contains { entry in
            switch entry.content {
            case .status: true
            case .message(let item): work[item.id]?.isEmpty == false
            default: false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if session.isGroup {
                Text(name)
                    .font(theme.interface(.caption))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
                    .padding(.leading, avatarSize + 8 + 12)
                    .accessibilityIdentifier("chat.author.\(name)")
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { onShowWork(target) } label: {
                    AgentAvatar(agent: model.chats.agent(author), size: avatarSize)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if hasWork {
                        Button { onShowWork(target) } label: { Label("Show Work", systemImage: "list.bullet.rectangle") }
                    }
                    if let text = lastMessageText {
                        Button { UIPasteboard.general.string = text } label: { Label("Copy Message", systemImage: "doc.on.doc") }
                    }
                }
                .accessibilityLabel(name)
                .accessibilityHint(hasWork ? "Shows what \(name) did" : "")
                .accessibilityIdentifier("chat.avatar.\(name)")
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(entries) { entry in
                        entryView(entry)
                            .transition(transition(for: entry))
                    }
                }
            }
        }
    }

    private var lastMessageText: String? {
        for entry in entries.reversed() { if case .message(let item) = entry.content { return item.text } }
        return nil
    }

    private func transition(for entry: RunEntry) -> AnyTransition {
        // The indicator steps aside quickly, so it never overlaps the bubble taking its place.
        if case .status = entry.content { return .asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.1))) }
        // A message fades in just after the indicator it replaces has gone, so the two never overlap.
        let insertion: AnyTransition = reduceMotion ? .opacity
            : .opacity.combined(with: .scale(scale: 0.97, anchor: .bottomLeading))
        return .asymmetric(insertion: insertion.animation(.easeOut(duration: 0.3).delay(0.1)), removal: .opacity)
    }

    @ViewBuilder private func entryView(_ entry: RunEntry) -> some View {
        switch entry.content {
        case .message(let item):
            AgentBubble(item: item)
        case .card(let item):
            QuietPermissionCard(item: item) { answer in session.resolvePermission(item.id, answer) }
        case .failure(let item):
            FailureNote(item: item, name: name, session: session)
        case .status(let thread):
            Button { onShowWork(.live(thread.key)) } label: {
                StatusIndicator(headline: thread.headline)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ActivityHeadline.spoken(name: name, headline: thread.headline))
            .accessibilityHint("Shows what \(name) is doing")
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityIdentifier("chat.status.\(name)")
        }
    }
}

struct AgentBubble: View {
    let item: ChatItem
    @Environment(\.theme) private var theme

    var body: some View {
        MarkdownBlocksView(blocks: MarkdownBlocks.parse(item.text), compact: true)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(theme.agentBubble, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .padding(.trailing, 36)
            .textSelection(.enabled)
            .accessibilityIdentifier("chat.assistant")
    }
}

// MARK: - Status

/// The working indicator: a small typing bubble, and beside it a short dim
/// caption (nothing until there's something worth saying). One line, a
/// fixed height, lighter than any message.
struct StatusIndicator: View {
    let headline: String?
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility sizes the caption goes under the dots, so it isn't cut to a word or two.
        let stack = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        stack {
            TypingDots()
            ZStack(alignment: .leading) {
                // Holds the caption's height whether or not it shows.
                Text("Ag").font(theme.interface(.footnote)).hidden()
                if let headline {
                    Text(headline)
                        .font(theme.interface(.footnote))
                        .foregroundStyle(theme.dim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .shimmer(active: !reduceMotion, color: theme.foreground)
                        .id(headline)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.28), value: headline)
        }
        .padding(.trailing, 24)
        .contentShape(Rectangle())
    }
}

/// Three dots in a small bubble, breathing in turn (a fade, so it stays under Reduce Motion).
struct TypingDots: View {
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .footnote) private var dot: CGFloat = 6

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: dot * 0.62) {
                ForEach(0..<3) { index in
                    let phase = (time * 1.35 - Double(index) * 0.22).truncatingRemainder(dividingBy: 1)
                    let wave = 0.5 + 0.5 * cos(phase * 2 * .pi)
                    Circle()
                        .fill(theme.secondary)
                        .frame(width: dot, height: dot)
                        .opacity(0.28 + 0.62 * wave)
                }
            }
            .padding(.horizontal, dot * 1.7)
            .padding(.vertical, dot * 1.45)
            .background(theme.agentBubble, in: Capsule())
        }
        .accessibilityHidden(true)
    }
}

extension View {
    /// A soft highlight sweeping across (status captions).
    func shimmer(active: Bool, color: Color) -> some View { modifier(Shimmer(active: active, color: color)) }
}

struct Shimmer: ViewModifier {
    let active: Bool
    let color: Color

    func body(content: Content) -> some View {
        if active {
            content.overlay {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    let period = 2.4
                    let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                    GeometryReader { geometry in
                        let band = max(60, geometry.size.width * 0.4)
                        LinearGradient(colors: [color.opacity(0), color.opacity(0.55), color.opacity(0)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: band)
                            .offset(x: -band + (geometry.size.width + band * 2) * phase)
                    }
                }
                .mask(content)
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// Three or more agents working: overlapping avatars, one typing bubble,
/// "3 agents are working…" over a line following whoever changed last.
struct CrowdIndicator: View {
    let threads: [ChatThread]
    let session: ChatSession
    let onTap: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 28
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Top left, top right, bottom centre, in units of the column's width.
    static let offsets: [CGSize] = [CGSize(width: -0.2, height: -0.18), CGSize(width: 0.2, height: -0.18), CGSize(width: 0, height: 0.2)]

    var body: some View {
        let line = session.crowd.shown?.line
        let stack = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        Button(action: onTap) {
            stack {
              HStack(spacing: 8) {
                // A small cluster that fits the avatar column, so the dots line up with the bubbles above.
                ZStack {
                    ForEach(Array(threads.prefix(3).enumerated()), id: \.element.key) { index, thread in
                        AgentAvatar(agent: model.chats.agent(thread.agentID), size: avatarSize * 0.66)
                            .overlay(Circle().stroke(theme.background.opacity(0.85), lineWidth: 1.2))
                            .offset(x: Self.offsets[index].width * avatarSize, y: Self.offsets[index].height * avatarSize)
                            .zIndex(Double(index))
                    }
                }
                .frame(width: avatarSize, height: avatarSize)
                TypingDots()
              }
                VStack(alignment: .leading, spacing: 1) {
                    Text(CrowdLine.title(threads.count))
                        .font(theme.interface(.caption))
                        .foregroundStyle(theme.secondary)
                    ZStack(alignment: .leading) {
                        Text("Ag").font(theme.interface(.caption)).hidden()
                        if let line {
                            Text(line)
                                .font(theme.interface(.caption))
                                .foregroundStyle(theme.dim)
                                .shimmer(active: !reduceMotion, color: theme.foreground)
                                .id(line)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeInOut(duration: 0.3), value: line)
                }
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .padding(.trailing, 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(CrowdLine.title(threads.count).replacingOccurrences(of: "…", with: "")
                            + (session.crowd.shown.map { ". " + ActivityHeadline.spoken(name: $0.name, headline: $0.headline) } ?? ""))
        .accessibilityHint("Shows who is doing what")
        .accessibilityIdentifier("chat.crowd")
    }
}

// MARK: - Cards and failures

/// The one approval left on the phone (deleting a file), calm and compact
/// in the agent's slot. The exact request stays behind the ⋯ menu.
struct QuietPermissionCard: View {
    let item: ChatItem
    let onAnswer: (PermissionAnswer) -> Void
    @Environment(\.theme) private var theme
    @State private var denying = false
    @State private var note = ""
    @State private var showingRequest = false

    var body: some View {
        if let ask = item.permission {
            let file = (ask.subject as NSString).lastPathComponent
            let deleting = ask.tool == "delete_file"
            Group {
                if item.status == .running {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(deleting ? "Delete \(file)?" : ask.title)
                            .font(theme.interface(.subheadline, weight: .semibold))
                            .foregroundStyle(theme.foreground)
                        Text(deleting ? "It goes to Recently Deleted, where you can restore it." : ask.subject)
                            .font(theme.interface(.caption))
                            .foregroundStyle(theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button { onAnswer(.allowOnce) } label: {
                                Text(deleting ? "Delete" : "Allow")
                                    .foregroundStyle(deleting ? theme.danger : theme.accent)
                            }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("permission.allow")
                            Button("Don’t Allow") { onAnswer(.deny(note: nil)) }
                                .buttonStyle(.glass)
                                .accessibilityIdentifier("permission.deny")
                            Menu {
                                if let rule = ask.suggestion {
                                    Button("Always Allow: \(rule.label)") { onAnswer(.always(rule)) }
                                        .accessibilityIdentifier("permission.always")
                                }
                                Button("Don’t Allow, with a Note…") { denying = true }
                                Button("Show Request") { showingRequest = true }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .foregroundStyle(theme.secondary)
                            .accessibilityLabel("More")
                            .accessibilityIdentifier("permission.more")
                        }
                        .font(theme.interface(.subheadline, weight: .medium))
                        .controlSize(.small)
                        .padding(.top, 6)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .background(theme.agentBubble, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .padding(.trailing, 36)
                } else {
                    Label {
                        Text("\(deleting ? "Delete \(file)" : ask.title) · \(item.detail ?? "")")
                    } icon: {
                        Image(systemName: item.status == .done ? "checkmark" : "xmark")
                    }
                    .font(theme.interface(.caption))
                    .foregroundStyle(theme.dim)
                    .lineLimit(1)
                    .accessibilityIdentifier("permission.outcome")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("permission.card")
            .alert("Don’t Allow", isPresented: $denying) {
                TextField("Note for the agent (optional)", text: $note)
                Button("Don’t Allow", role: .destructive) { onAnswer(.deny(note: note)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The agent is told you declined, with your note.")
            }
            .alert(ask.title, isPresented: $showingRequest) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(ask.full)
            }
        }
    }
}

/// "Lorekeeper couldn't finish: …", quietly, with Retry where it helps.
struct FailureNote: View {
    let item: ChatItem
    let name: String
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(QuietFailure.note(name: name, reason: item.text))
                .font(theme.interface(.footnote))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat.error")
            let canRetry = item.retryThread.flatMap(session.thread(key:))?.lifecycle.canRetry == true
            if item.needsKey || canRetry {
                HStack(spacing: 8) {
                    if item.needsKey {
                        Button("Open Settings") { model.showSettings = true }.buttonStyle(.glass)
                    }
                    if canRetry {
                        Button("Retry") { session.retry(item, context: model.turnContext()) }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("chat.retry")
                    }
                }
                .font(theme.interface(.caption, weight: .medium))
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .padding(.trailing, 36)
    }
}

// MARK: - Details

/// Details on demand: the only place technical detail lives.
struct AgentWorkSheet: View {
    let target: WorkTarget
    let session: ChatSession
    let onOpen: (String) -> Void

    var body: some View {
        NavigationStack {
            switch target {
            case .crowd:
                CrowdList(session: session, onOpen: onOpen)
            default:
                AgentWorkView(target: target, session: session, onOpen: onOpen)
            }
        }
    }
}

private struct CrowdList: View {
    let session: ChatSession
    let onOpen: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(session.workingThreads, id: \.key) { thread in
            NavigationLink(value: thread.key) {
                HStack(spacing: 12) {
                    AgentAvatar(agent: model.chats.agent(thread.agentID), size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(thread.agentID.map { session.name(of: $0, in: model.chats.agents) } ?? "Claude")
                            .font(theme.interface(.body, weight: .medium))
                        Text(thread.headline ?? "Working…").font(theme.interface(.footnote)).foregroundStyle(theme.secondary).lineLimit(1)
                    }
                }
            }
        }
        .navigationTitle(CrowdLine.title(session.workingThreads.count).replacingOccurrences(of: "…", with: ""))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) { key in AgentWorkView(target: .live(key), session: session, onOpen: onOpen) }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

struct AgentWorkView: View {
    let target: WorkTarget
    let session: ChatSession
    let onOpen: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing: ChatItem?

    private var thread: ChatThread? {
        if case .live(let key) = target { return session.thread(key: key) }
        return nil
    }

    private var messages: [ChatItem] {
        guard case .finished(let ids) = target else { return [] }
        return ids.compactMap { id in session.items.first { $0.id == id } }
    }

    private var author: UUID? { thread?.agentID ?? messages.first?.author }
    private var name: String { author.map { session.name(of: $0, in: model.chats.agents) } ?? "Claude" }
    private var isLive: Bool { thread?.isRunning == true }

    private var steps: [ChatItem] {
        if let thread {
            return thread.turnID.map(session.steps(inTurn:)) ?? []
        }
        let work = session.transcriptBlocks().work
        let ids = messages.flatMap { work[$0.id] ?? [] }
        return ids.compactMap { id in session.items.first { $0.id == id } }
    }

    private var elapsed: Double? {
        if let thread, let started = thread.turnStarted, !isLive {
            return session.items.last { $0.turn == thread.turnID && $0.elapsed != nil }?.elapsed ?? Date().timeIntervalSince(started)
        }
        return messages.last?.elapsed ?? steps.last?.elapsed
    }

    /// Files the turn changed (latest change per file), newest last.
    private var changed: [ChatItem] {
        var seen: [String: ChatItem] = [:]
        var order: [String] = []
        for step in steps {
            guard let change = step.change else { continue }
            if seen[change.path] == nil { order.append(change.path) }
            seen[change.path] = step
        }
        return order.compactMap { seen[$0] }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if !changed.isEmpty { filesSection }
                stepsSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(item: $reviewing) { item in
            if let change = item.change {
                ChangeSheet(itemID: item.id, change: change, session: session) { path in
                    reviewing = nil
                    open(path)
                }
                .environment(\.theme, theme)
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func open(_ path: String) {
        dismiss()
        onOpen(path)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            AgentAvatar(agent: model.chats.agent(author), size: 48)
            VStack(alignment: .leading, spacing: 3) {
                if isLive, let thread {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let seconds = thread.turnStarted.map { context.date.timeIntervalSince($0) } ?? 0
                        Text("Working · \(WorkSummary.clock(seconds))")
                            .font(theme.interface(.subheadline, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(theme.foreground)
                    }
                    .accessibilityIdentifier("details.clock")
                    Text(thread.headline ?? "Thinking…")
                        .font(theme.interface(.footnote))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(2)
                } else {
                    let summary = WorkSummary.make(steps.filter { $0.kind == .tool }.map(Self.step), elapsed: elapsed)
                    Text(summary?.text ?? "No steps")
                        .font(theme.interface(.subheadline, weight: .medium))
                        .foregroundStyle(theme.foreground)
                    Text(summary == nil ? "\(name) answered without using any tools." : "Finished")
                        .font(theme.interface(.footnote))
                        .foregroundStyle(theme.secondary)
                }
            }
            Spacer(minLength: 0)
            if isLive, let thread {
                Button(role: .destructive) { session.stop(thread) } label: {
                    Text(thread.stopping ? "Stopping…" : "Stop")
                        .font(theme.interface(.subheadline, weight: .semibold))
                        .foregroundStyle(thread.stopping ? theme.secondary : theme.danger)
                }
                .buttonStyle(.glass)
                .disabled(thread.stopping)
                .accessibilityLabel(thread.stopping ? "Stopping \(name)" : "Stop \(name)")
                .accessibilityIdentifier("details.stop")
            }
        }
    }

    private static func step(_ item: ChatItem) -> WorkSummary.Step {
        let kind: WorkSummary.Step.Change? = switch item.change?.kind {
        case .created: .created
        case .edited: .edited
        case .moved: .moved
        case nil: nil
        }
        return WorkSummary.Step(changed: item.change?.undone == true ? nil : item.change?.path, change: kind, failed: item.status == .failed)
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Files changed")
            VStack(spacing: 0) {
                ForEach(changed) { item in
                    if let change = item.change {
                        HStack(spacing: 10) {
                            Image(systemName: change.undone == true ? "arrow.uturn.backward" : change.kind == .created ? "doc.badge.plus" : "doc.text")
                                .foregroundStyle(theme.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((change.path as NSString).lastPathComponent)
                                    .font(theme.interface(.callout, weight: .medium))
                                    .foregroundStyle(theme.foreground)
                                Text(change.undone == true ? "Undone" : change.summary)
                                    .font(theme.interface(.caption))
                                    .foregroundStyle(theme.secondary)
                            }
                            .lineLimit(1)
                            Spacer(minLength: 8)
                            Button("Review") { reviewing = item }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .accessibilityIdentifier("details.review.\(change.path)")
                            Button { open(change.path) } label: { Image(systemName: "arrow.up.forward.square") }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .accessibilityLabel("Open \((change.path as NSString).lastPathComponent)")
                        }
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("details.file")
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(isLive ? "Steps so far" : "Steps")
            if steps.isEmpty {
                Text(isLive ? "Nothing yet." : "None.")
                    .font(theme.interface(.footnote))
                    .foregroundStyle(theme.secondary)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(steps) { step in
                    StepRow(item: step, onOpen: open)
                    if step.id != steps.last?.id { Divider().overlay(theme.hairline) }
                }
            }
            .padding(.horizontal, steps.isEmpty ? 0 : 12)
            .background(steps.isEmpty ? Color.clear : theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(theme.interface(.footnote, weight: .semibold))
            .foregroundStyle(theme.secondary)
            .textCase(.uppercase)
    }
}

/// One step: what it did, Open for a file it touched, and the exact input behind a disclosure.
private struct StepRow: View {
    let item: ChatItem
    let onOpen: (String) -> Void
    @Environment(\.theme) private var theme
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Group {
                    if item.kind == .note {
                        Image(systemName: "text.bubble").foregroundStyle(theme.dim)
                    } else {
                        switch item.status {
                        case .running: ProgressView().controlSize(.mini)
                        case .done: Image(systemName: "checkmark").foregroundStyle(theme.secondary)
                        case .failed: Image(systemName: "xmark").foregroundStyle(theme.danger)
                        }
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 18)
                Text(item.kind == .note ? "“\(item.text.trimmingCharacters(in: .whitespacesAndNewlines))”" : item.text)
                    .font(theme.interface(.footnote))
                    .italic(item.kind == .note)
                    .foregroundStyle(item.kind == .note ? theme.secondary : theme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let path = item.path, item.kind == .tool {
                    Button("Open") { onOpen(path) }
                        .font(theme.interface(.caption, weight: .medium))
                        .buttonStyle(.borderless)
                        .foregroundStyle(theme.accent)
                }
                if item.input != nil {
                    Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .foregroundStyle(theme.dim)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Hide input" : "Show input")
                }
            }
            if expanded, let input = item.input {
                VStack(alignment: .leading, spacing: 4) {
                    if let tool = item.tool {
                        Text(tool).font(theme.mono(.caption2)).foregroundStyle(theme.secondary)
                    }
                    Text(input)
                        .font(theme.mono(.caption2))
                        .foregroundStyle(theme.foreground)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(theme.codeBlockBackground, in: RoundedRectangle(cornerRadius: 8))
                .padding(.leading, 28)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 9)
        .accessibilityIdentifier("details.step")
    }
}
