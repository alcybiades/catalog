import SwiftUI
import AppKit

// MARK: - Header

/// The panel header's three slots: the leading view (the chat title) takes
/// what's left beside the others; the center view sits at the header's
/// true center, whatever the sides measure; the trailing view (buttons)
/// hugs the right edge. Without `centered`, the middle view is ignored and
/// the leading view runs up to the trailing one.
struct HeaderLayout: Layout {
    var centered: Bool
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        let width = proposal.width ?? sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(0, subviews.count - 1))
        return CGSize(width: width, height: proposal.height ?? height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else {
            for subview in subviews { subview.place(at: bounds.origin, proposal: .unspecified) }
            return
        }
        let (leading, center, trailing) = (subviews[0], subviews[1], subviews[2])
        let trailingSize = trailing.sizeThatFits(.unspecified)
        trailing.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(trailingSize))
        var leadingLimit = bounds.maxX - trailingSize.width - spacing
        if centered {
            let centerSize = center.sizeThatFits(.unspecified)
            center.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(centerSize))
            leadingLimit = min(leadingLimit, bounds.midX - centerSize.width / 2 - spacing)
        } else {
            center.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .zero)
        }
        let width = max(0, leadingLimit - bounds.minX)
        let leadingSize = leading.sizeThatFits(ProposedViewSize(width: width, height: bounds.height))
        leading.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                      proposal: ProposedViewSize(width: min(width, leadingSize.width), height: bounds.height))
    }
}

/// The header's center: the chat's agents. For now an empty circle with a
/// plus, shown only when the window has a folder open (agents live there).
struct AgentAvatarSlot: View {
    let session: AgentSession
    var onTap: () -> Void

    static let size: CGFloat = 26

    var body: some View {
        if session.workspaceRoot != nil {
            Button(action: onTap) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(width: Self.size, height: Self.size)
                    .overlay(Circle().strokeBorder(WikiTheme.secondary.opacity(0.6), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Add an Agent")
            .accessibilityLabel("Add an Agent")
        } else {
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

// MARK: - Chat list

/// A chat's picture in the list. For now, its model's symbol.
struct ChatAvatar: View {
    let conversation: AgentConversation
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: conversation.backend.symbol)
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(WikiTheme.secondary)
            .frame(width: size, height: size)
            .background(WikiTheme.wash.opacity(0.09), in: Circle())
            .overlay(Circle().strokeBorder(WikiTheme.hairline, lineWidth: 1))
    }
}

/// The chat list: a panel hung from the header's title, over the window,
/// like the Messages sidebar. A child window leaves the header's drag
/// alone and draws the same over the floating and docked panels; it never
/// takes key, so the arrow keys, Return and Escape are read as they arrive.
@MainActor
final class ChatListPopover {
    private static var current: ChatListPopover?
    static var isShown: Bool { current != nil }

    private let panel: ChatListPanel
    private let model: ChatListModel
    private weak var anchor: NSView?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    static let width: CGFloat = 320
    static let maxHeight: CGFloat = 460

    /// Opens the list under `anchor`, or closes it if open there.
    static func toggle(session: AgentSession, anchor: NSView) {
        if let current, current.anchor === anchor {
            dismiss()
            return
        }
        show(session: session, anchor: anchor)
    }

    static func show(session: AgentSession, anchor: NSView) {
        dismiss()
        guard let window = anchor.window else { return }
        current = ChatListPopover(session: session, anchor: anchor, parent: window)
    }

    static func dismiss() {
        current?.close()
        current = nil
    }

    private init(session: AgentSession, anchor: NSView, parent: NSWindow) {
        self.anchor = anchor
        model = ChatListModel(session: session)
        panel = ChatListPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = parent.level
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        let model = model
        model.dismiss = { ChatListPopover.dismiss() }
        model.resize = { [weak self] in self?.layout() }
        let host = ChatListHostingView(rootView: ChatListView(model: model))
        panel.contentView = host
        layout()
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        let center = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSWindow.willCloseNotification, NSWindow.didResizeNotification] {
            observers.append(center.addObserver(forName: name, object: name == NSApplication.didResignActiveNotification ? nil : parent,
                                                queue: .main) { _ in
                MainActor.assumeIsolated { ChatListPopover.dismiss() }
            })
        }
    }

    /// Below the title, as tall as its rows (up to `maxHeight` and the
    /// window's bottom), inside the window's width.
    private func layout() {
        guard let anchor, let parent = anchor.window else { return }
        let anchorRect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let frame = parent.frame
        let width = min(Self.width, frame.width - 16)
        let below = anchorRect.minY - 6 - (frame.minY + 12)
        let height = min(model.contentHeight, Self.maxHeight, max(160, below))
        var x = anchorRect.minX - 10
        x = min(max(x, frame.minX + 8), frame.maxX - width - 8)
        panel.setFrame(NSRect(x: x, y: anchorRect.minY - 6 - height, width: width, height: height), display: true)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyDown {
            switch event.keyCode {
            case 125: model.move(1); return nil                  // down
            case 126: model.move(-1); return nil                 // up
            case 36, 76: model.activateHighlighted(); return nil // return, enter
            case 53: ChatListPopover.dismiss(); return nil       // escape
            default: return event
            }
        }
        guard event.window !== panel else { return event }
        // A click on the title closes the list instead of reopening it.
        if let anchor, event.window === anchor.window,
           anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) {
            ChatListPopover.dismiss()
            return nil
        }
        ChatListPopover.dismiss()
        return event
    }

    private func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
    }
}

/// Never key: the editor keeps focus while the list is open.
final class ChatListPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click though its window isn't key.
private final class ChatListHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The list's rows and keyboard highlight: row 0 is New Session, then the
/// chats, most recent first.
@MainActor @Observable
final class ChatListModel {
    let session: AgentSession
    var highlighted: Int?
    @ObservationIgnored var dismiss: () -> Void = {}
    @ObservationIgnored var resize: () -> Void = {}

    static let newRowHeight: CGFloat = 38
    static let rowHeight: CGFloat = 64
    static let padding: CGFloat = 6

    init(session: AgentSession) {
        self.session = session
        let chats = session.store.recent
        highlighted = chats.firstIndex { $0 === session.current }.map { $0 + 1 } ?? 0
    }

    var chats: [AgentConversation] { session.store.recent }

    var contentHeight: CGFloat {
        Self.padding * 2 + Self.newRowHeight + 9 + CGFloat(chats.count) * Self.rowHeight
    }

    func move(_ delta: Int) {
        let count = chats.count + 1
        highlighted = max(0, min(count - 1, (highlighted ?? (delta > 0 ? -1 : count)) + delta))
    }

    func activateHighlighted() {
        guard let highlighted else { return }
        if highlighted == 0 {
            newSession()
        } else if chats.indices.contains(highlighted - 1) {
            select(chats[highlighted - 1])
        }
    }

    func newSession() {
        dismiss()
        withAnimation(.snappy) { session.newConversation() }
    }

    func select(_ conversation: AgentConversation) {
        dismiss()
        session.select(conversation)
    }

    func close(_ conversation: AgentConversation) {
        session.close(conversation)
        highlighted = highlighted.map { min($0, chats.count) }
        resize()
    }
}

private struct ChatListView: View {
    let model: ChatListModel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    newSessionRow
                    Rectangle().fill(WikiTheme.hairline).frame(height: 1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                    ForEach(Array(model.chats.enumerated()), id: \.element.id) { offset, conversation in
                        ChatRow(conversation: conversation, isCurrent: conversation === model.session.current,
                                isHighlighted: model.highlighted == offset + 1,
                                select: { model.select(conversation) },
                                close: { model.close(conversation) },
                                hover: { if $0 { model.highlighted = offset + 1 } })
                            .id(conversation.id)
                    }
                }
                .padding(ChatListModel.padding)
            }
            .scrollIndicators(.automatic)
            .onChange(of: model.highlighted) { _, row in
                guard let row else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    if row == 0 { proxy.scrollTo("new") } else if model.chats.indices.contains(row - 1) { proxy.scrollTo(model.chats[row - 1].id) }
                }
            }
            .onAppear {
                if let row = model.highlighted, row > 0, model.chats.indices.contains(row - 1) {
                    proxy.scrollTo(model.chats[row - 1].id, anchor: .center)
                }
            }
        }
        // Glass under a near-opaque wash of the page color: legible over
        // any transcript, in light and dark themes alike.
        .background {
            ZStack {
                PanelGlass(tint: ChatDock.panelTint, cornerRadius: 14)
                WikiTheme.background.opacity(0.9)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(WikiTheme.wash.opacity(0.12), lineWidth: 1))
        .tint(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
        .environment(\.colorScheme, WikiTheme.colorScheme)
    }

    private var newSessionRow: some View {
        Button(action: model.newSession) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(width: 30)
                Text("New Session")
                    .font(WikiTheme.interface(size: 13, weight: .medium))
                    .foregroundStyle(WikiTheme.foreground)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: ChatListModel.newRowHeight)
            .background(model.highlighted == 0 ? WikiTheme.wash.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { model.highlighted = 0 } }
        .id("new")
    }
}

/// One chat: its avatar, title, last message, time, and whether it has
/// unread replies or is working.
private struct ChatRow: View {
    let conversation: AgentConversation
    let isCurrent: Bool
    let isHighlighted: Bool
    let select: () -> Void
    let close: () -> Void
    let hover: (Bool) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Circle()
                .fill(conversation.isUnread ? WikiTheme.link : .clear)
                .frame(width: 7, height: 7)
                .frame(width: 14)
                .accessibilityLabel(conversation.isUnread ? "Unread" : "")
            ChatAvatar(conversation: conversation)
                .padding(.trailing, 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(conversation.title)
                        .font(WikiTheme.interface(size: 13, weight: conversation.isUnread ? .bold : .semibold))
                        .foregroundStyle(WikiTheme.heading)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    trailing
                }
                Text(preview)
                    .font(WikiTheme.interface(size: 11.5))
                    .foregroundStyle(WikiTheme.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.trailing, 10)
        .frame(height: ChatListModel.rowHeight)
        .background(background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0; hover($0) }
        .contextMenu {
            Button("Close", systemImage: "xmark", action: close)
        }
        .help(conversation.title)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var preview: String {
        let text = ChatSummary.preview(of: conversation.items)
        return text.isEmpty ? "No messages yet" : text
    }

    private var background: Color {
        if isCurrent { return WikiTheme.wash.opacity(isHighlighted ? 0.14 : 0.11) }
        return isHighlighted ? WikiTheme.wash.opacity(0.06) : .clear
    }

    /// The time; a spinner while working; a close button on hover.
    @ViewBuilder
    private var trailing: some View {
        if hovering {
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(WikiTheme.dim)
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
        } else if conversation.isResponding {
            ProgressView()
                .controlSize(.mini)
                .frame(height: 12)
                .accessibilityLabel("Working")
        } else {
            Text(ChatSummary.relativeTime(conversation.lastActivity))
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .monospacedDigit()
        }
    }
}

/// An AppKit view behind a SwiftUI view, so a window can be hung from it.
/// It takes no clicks.
struct ViewAnchor: NSViewRepresentable {
    let reference: ViewAnchor.Reference

    final class Reference {
        weak var view: NSView?
    }

    private final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Anchor()
        reference.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        reference.view = view
    }
}
