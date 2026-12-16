import AppKit
import SwiftUI

// The permission card in the transcript, and the lists of remembered rules
// (an agent's Get Info sheet, Settings → Agent Permissions…).

/// A request in the chat, calm and compact: one line saying what and why
/// ("Wants to delete the Renders folder (214 files) · That’s most of the
/// files…"), the exact command or path behind "Details", and Allow once,
/// Always allow, Deny (with an optional note). Once answered it shrinks to
/// its title and outcome. The request's text is never shortened: a long one
/// scrolls in its box, and Details also shows everything the agent sent.
struct PermissionCard: View {
    let item: AgentConversation.Item
    let ask: PermissionAsk
    let resolve: (PermissionAnswer) -> Void

    @State private var expanded = false
    @State private var denying = false
    @State private var note = ""

    private var pending: Bool { item.status == .running }
    private var lines: Int { ask.subject.split(separator: "\n", omittingEmptySubsequences: false).count }

    private var icon: String {
        switch ask.kind {
        case .blocked: "exclamationmark.shield"
        case .access: "lock.open"
        case .tool: "hand.raised"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(ask.kind == .blocked ? WikiTheme.danger : WikiTheme.link)
                headline
                Spacer(minLength: 0)
                disclosure
            }
            if expanded { details }
            if pending { buttons } else { outcome }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(pending ? WikiTheme.link.opacity(0.4) : WikiTheme.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permission request: \(ask.title)")
    }

    /// What, then why, as one wrapped line.
    private var headline: some View {
        let title = Text(ask.title).font(WikiTheme.interface(size: 12.5, weight: .semibold)).foregroundColor(WikiTheme.heading)
        let why = Text(pending && !ask.reason.isEmpty ? "  " + ask.reason : "")
            .font(WikiTheme.interface(size: 11.5)).foregroundColor(WikiTheme.secondary)
        return Text("\(title)\(why)")
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private var disclosure: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 3) {
                Text("Details")
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .buttonStyle(.plain)
        .font(WikiTheme.interface(size: 11, weight: .medium))
        .foregroundStyle(WikiTheme.secondary)
        .accessibilityLabel(expanded ? "Hide details" : "Show details")
    }

    /// The exact command, path or URL (wrapped, selectable, never cut), the
    /// whole request when it says more, and the Always rule spelled out.
    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !pending, !ask.reason.isEmpty {
                Text(ask.reason)
                    .font(WikiTheme.interface(size: 11.5))
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            codeBox(ask.subject, maxHeight: 180)
            if lines > 8 {
                Text("\(lines) lines · scroll to read all of it")
                    .font(WikiTheme.interface(size: 10.5))
                    .foregroundStyle(WikiTheme.dim)
            }
            if ask.full != ask.subject { codeBox(ask.full, maxHeight: 220) }
            if pending, let rule = ask.suggestion {
                Text("Always allow: \(rule.label), for this agent in this folder.")
                    .font(WikiTheme.interface(size: 10.5))
                    .foregroundStyle(WikiTheme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func codeBox(_ text: String, maxHeight: CGFloat) -> some View {
        ScrollView {
            Text(text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(WikiTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(WikiTheme.codeBlockBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var buttons: some View {
        let allowTitle = ask.kind == .blocked ? (ask.suggestion == nil ? "Retry" : "Allow & Retry")
            : ask.kind == .access ? "Allow in Chat" : "Allow Once"
        VStack(alignment: .leading, spacing: 8) {
            if denying {
                TextField("Note to the agent (optional)", text: $note)
                    .textFieldStyle(.roundedBorder)
                    .font(WikiTheme.interface(size: 12))
                    .onSubmit { resolve(.deny(note: note)) }
            }
            // One row when the panel is wide enough; otherwise Deny goes below.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    allowButtons(allowTitle)
                    Spacer(minLength: 8)
                    denyButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) { allowButtons(allowTitle) }
                    denyButton
                }
            }
            .font(WikiTheme.interface(size: 12))
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private func allowButtons(_ allowTitle: String) -> some View {
        Button(allowTitle) { resolve(.allowOnce) }
            .buttonStyle(.glassPill)
            .fixedSize()
        if let rule = ask.suggestion {
            Button(ask.kind == .blocked ? "Always & Retry" : "Always Allow") { resolve(.always(rule)) }
                .buttonStyle(.glassPill)
                .fixedSize()
                .help("Remember for this agent in this folder: \(rule.label). Revoke it in the agent’s Get Info or in Settings.")
        }
    }

    @ViewBuilder
    private var denyButton: some View {
        if ask.kind == .blocked {
            Button("Dismiss") { resolve(.deny(note: nil)) }
                .buttonStyle(.glassPill)
                .fixedSize()
        } else {
            Button(denying ? "Send Denial" : "Deny…") {
                if denying { resolve(.deny(note: note)) } else { denying = true }
            }
            .buttonStyle(.glassPill)
            .fixedSize()
        }
    }

    private var outcome: some View {
        Label(item.detail ?? (item.status == .done ? "Allowed" : "Denied"),
              systemImage: item.status == .done ? "checkmark.circle" : "xmark.circle")
            .font(WikiTheme.interface(size: 11.5, weight: .medium))
            .foregroundStyle(item.status == .done ? WikiTheme.code : WikiTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Remembered rules

/// One agent's (or the assistant's) remembered rules in one folder, each revocable.
struct PermissionRulesList: View {
    let folder: String
    let agent: String
    var emptyText = "Nothing remembered yet. When you choose Always Allow on a request, it’s listed here."
    private var store: AgentPermissionStore { .shared }

    var body: some View {
        let _ = store.revision
        let rules = store.all().first { $0.folder == folder }?.agents[agent] ?? []
        VStack(spacing: 1) {
            if rules.isEmpty {
                Text(emptyText)
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            ForEach(rules) { rule in
                HStack(spacing: 8) {
                    Image(systemName: Self.symbol(rule.kind))
                        .frame(width: 16)
                        .foregroundStyle(WikiTheme.secondary)
                    Text(rule.label)
                        .font(WikiTheme.interface(size: 12))
                        .foregroundStyle(WikiTheme.foreground)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(rule.value)
                    Spacer(minLength: 0)
                    Button("Revoke") { store.remove(rule, folder: folder, agent: agent) }
                        .buttonStyle(.plain)
                        .font(WikiTheme.interface(size: 11.5, weight: .semibold))
                        .foregroundStyle(WikiTheme.link)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
        }
        .padding(4)
    }

    static func symbol(_ kind: PermissionRule.Kind) -> String {
        switch kind {
        case .command: "terminal"
        case .domain: "globe"
        case .folder: "folder"
        case .tool: "wrench.and.screwdriver"
        }
    }
}

/// Settings → Agent Permissions…: every folder's remembered rules.
struct AgentPermissionsSettingsView: View {
    private var store: AgentPermissionStore { .shared }

    var body: some View {
        let _ = store.revision
        let files = store.all()
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("What you chose Always Allow for, per folder and agent. Agents work freely in their folder and a scratch folder; what Settings → “ask before” covers asks in the chat. Revoking applies from the next request.")
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if files.isEmpty {
                    Text("Nothing remembered.")
                        .font(WikiTheme.interface(size: 12.5))
                        .foregroundStyle(WikiTheme.foreground)
                }
                ForEach(files, id: \.folder) { file in
                    VStack(alignment: .leading, spacing: 6) {
                        Label((file.folder as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                            .font(WikiTheme.interface(size: 12.5, weight: .semibold))
                            .foregroundStyle(WikiTheme.heading)
                        ForEach(file.agents.keys.sorted(), id: \.self) { agent in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.name(agent, folder: file.folder))
                                    .font(WikiTheme.interface(size: 11, weight: .medium))
                                    .foregroundStyle(WikiTheme.secondary)
                                PermissionRulesList(folder: file.folder, agent: agent)
                                    .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 520, height: 420)
        .background(WikiTheme.background.ignoresSafeArea())
    }

    private static func name(_ key: String, folder: String) -> String {
        guard key != AgentPermissionStore.assistantKey else { return "Assistant" }
        guard let id = UUID(uuidString: key) else { return key }
        return AgentRoster.roster(for: URL(fileURLWithPath: folder)).agent(id: id)?.name ?? "Removed agent"
    }
}

/// The window Settings opens.
@MainActor enum AgentPermissionsWindow {
    private static var window: NSWindow?

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentViewController: NSHostingController(rootView: AgentPermissionsSettingsView()))
        window.title = "Agent Permissions"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }
}
