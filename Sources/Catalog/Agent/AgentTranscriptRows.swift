import SwiftUI
import AppKit

/// One row of the transcript, laid out like a Messages group chat: in a
/// chat with agents, an avatar gutter on the left with the face beside the
/// last row of each agent's run and its name small above the first; the
/// user's messages are bubbles on the right. Clicking an avatar (or "Show
/// Work") opens what that turn did; a working agent's row opens it live.
struct AgentTranscriptRowView: View {
    let placed: AgentPlacedRow
    let chat: AgentConversation
    /// The chat has agents: rows keep a gutter for their faces.
    let gutter: Bool
    let isFirst: Bool
    let font: ReaderFont
    let mentions: [(id: UUID, name: String)]
    let openFile: (URL) -> Void
    let openMedia: (AgentMedia) -> Void
    /// Part of the selected conversation (⌘A).
    var selected = false
    /// The row whose details popover is open.
    @Binding var details: String?

    static let avatarSize: CGFloat = 26
    static let gutterSpacing: CGFloat = 9
    /// Where an agent's text starts, so pieces outside the rows line up with it.
    static var textInset: CGFloat { avatarSize + gutterSpacing }

    private var row: AgentTranscriptRow { placed.row }

    private var isUser: Bool {
        if case .item(let item) = row { return item.kind == .user }
        return false
    }

    /// The user's words or an agent's, which Copy takes.
    private var isMessage: Bool {
        if case .item(let item) = row { return item.kind == .user || item.kind == .assistant }
        return false
    }

    private var isCrowd: Bool {
        if case .crowd = row { return true }
        return false
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: Self.gutterSpacing) {
            if gutter && !isUser && !isCrowd {
                face.frame(width: Self.avatarSize)
            }
            VStack(alignment: .leading, spacing: 3) {
                if showsName, let author = row.author {
                    Text(chat.name(of: author))
                        .font(WikiTheme.interface(size: 11, weight: .medium))
                        .foregroundStyle(WikiTheme.dim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.bottom, 1)
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background {
            if selected, isMessage {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(WikiTheme.selection).padding(-4)
            }
        }
        .padding(.top, topGap)
        .popover(isPresented: presented, arrowEdge: .leading) {
            // The theme's own colors, whatever the system's appearance.
            detailsView
                .presentationBackground(WikiTheme.background)
                .environment(\.colorScheme, WikiTheme.colorScheme)
                .preferredColorScheme(WikiTheme.colorScheme)
        }
    }

    /// Tight within a run, more between speakers (as in Messages); working
    /// agents' rows sit close together.
    private var topGap: CGFloat {
        if isFirst { return 0 }
        if !placed.firstOfRun { return 5 }
        if isStatus, placed.followsStatus { return 8 }
        return 16
    }

    /// The name above a run of an agent's messages (a status row says it in its caption).
    private var showsName: Bool {
        guard placed.firstOfRun, gutter else { return false }
        switch row {
        // A failure note names the agent itself.
        case .item(let item): return item.author != nil && item.kind != .user && item.kind != .error
        case .card: return true
        case .status, .crowd: return false
        }
    }

    // MARK: Gutter

    @ViewBuilder
    private var face: some View {
        if placed.lastOfRun, let author = row.author {
            Button { details = placed.id } label: {
                AgentFace(profile: chat.profile(author), size: Self.avatarSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isStatus ? "Show what \(chat.name(of: author)) is doing" : "Show Work")
            .accessibilityLabel("\(chat.name(of: author)): Show Work")
            .padding(.bottom, isStatus ? (AgentStatusRow.height - Self.avatarSize) / 2 : 0)
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private var isStatus: Bool {
        if case .status = row { return true }
        return false
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch row {
        case .item(let item) where item.kind == .error:
            failureNote(item)
        case .item(let item), .card(let item):
            ItemView(item: item, font: font, mentions: mentions, openFile: openFile, openMedia: openMedia,
                     resolvePermission: { [weak chat] in chat?.resolvePermission(item.id, $0) },
                     showWork: item.kind == .assistant ? { details = placed.id } : nil)
        case .status(let status):
            AgentStatusRow(status: status, name: placed.firstOfRun ? status.agent.map(chat.name(of:)) : nil)
                .onTapGesture { details = placed.id }
                .help("Show what's happening")
        case .crowd(let statuses):
            AgentCrowdRow(statuses: statuses, profiles: statuses.compactMap { $0.agent.flatMap(chat.profile) },
                          name: { chat.name(of: $0 ?? UUID()) })
                .onTapGesture { details = placed.id }
                .help("Show what's happening")
        }
    }

    /// A turn that failed, quietly: "Lorekeeper couldn't finish: …", with
    /// Retry while it's the agent's latest word. Notices read as they are.
    private func failureNote(_ item: AgentConversation.Item) -> some View {
        let notice = item.detail == AgentConversation.Item.noticeDetail || item.text.contains("Settings (⌘,)")
        let reason = Self.plainReason(item.text)
        let text = notice ? item.text : (item.author.map { "\(chat.name(of: $0)) couldn’t finish: " } ?? "Couldn’t finish: ") + reason
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: notice ? "info.circle" : "exclamationmark.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WikiTheme.dim)
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !notice, canRetry(item) {
                    Button("Retry") { [weak chat] in
                        guard let chat else { return }
                        chat.retry(chat.threadFor(author: item.author), failure: reason)
                    }
                    .buttonStyle(.plain)
                    .font(WikiTheme.interface(size: 12, weight: .medium))
                    .foregroundStyle(WikiTheme.link)
                }
            }
        }
        .frame(minHeight: Self.avatarSize - 4, alignment: .leading)
        .help(item.text)
    }

    /// The first line, short: never a stack trace.
    static func plainReason(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? text
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }

    /// Retry fits the agent's latest failure, while it isn't working.
    private func canRetry(_ item: AgentConversation.Item) -> Bool {
        let thread = chat.threadFor(author: item.author)
        guard !thread.isRunning, let index = chat.items.firstIndex(where: { $0.id == item.id }) else { return false }
        return !chat.items[(index + 1)...].contains { $0.author == item.author && $0.kind != .user }
    }

    // MARK: Details

    private var presented: Binding<Bool> {
        Binding(get: { details == placed.id }, set: { if !$0, details == placed.id { details = nil } })
    }

    @ViewBuilder
    private var detailsView: some View {
        switch row {
        case .status(let status):
            let thread = chat.threadFor(author: status.agent)
            if let activity = chat.liveActivity(of: thread) {
                AgentWorkDetails(activity: activity, profile: status.agent.flatMap(chat.profile),
                                 name: status.agent.map(chat.name(of:)) ?? "Assistant", live: thread, headline: status.headline,
                                 openFile: openFile, stop: { [weak chat] in chat?.stop(thread) })
            }
        case .crowd(let statuses):
            AgentCrowdDetails(statuses: statuses, chat: chat)
        case .item(let item), .card(let item):
            let thread = chat.threadFor(author: item.author)
            let isLive = item.turn != nil && item.turn == thread.turn?.id
            if let activity = isLive ? chat.liveActivity(of: thread) : chat.activity(containing: item.id) {
                AgentWorkDetails(activity: activity, profile: item.author.flatMap(chat.profile),
                                 name: item.author.map(chat.name(of:)) ?? "Assistant", live: isLive ? thread : nil,
                                 headline: chat.liveStatuses.first { $0.agent == item.author }?.headline,
                                 openFile: openFile, stop: { [weak chat] in chat?.stop(thread) })
            }
        }
    }
}

/// The crowd row's popover: each working agent, what it's doing, and Stop.
struct AgentCrowdDetails: View {
    let statuses: [AgentLiveStatus]
    let chat: AgentConversation

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(statuses) { status in
                let thread = chat.threadFor(author: status.agent)
                HStack(spacing: 10) {
                    AgentFace(profile: status.agent.flatMap(chat.profile), size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(status.agent.map(chat.name(of:)) ?? "Assistant")
                            .font(WikiTheme.interface(size: 12.5, weight: .semibold))
                            .foregroundStyle(WikiTheme.heading)
                            .lineLimit(1)
                        Text(thread.isStopping ? "Stopping…" : (status.headline.map { $0 + "…" } ?? "Working…"))
                            .font(WikiTheme.interface(size: 11.5))
                            .foregroundStyle(WikiTheme.dim)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    Button(thread.isStopping ? "Stopping…" : "Stop") { [weak chat] in chat?.stop(thread) }
                        .buttonStyle(.glassPill)
                        .font(WikiTheme.interface(size: 11.5, weight: .medium))
                        .disabled(thread.isStopping)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
    }
}
