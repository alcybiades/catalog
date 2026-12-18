import AppKit
import SwiftUI

/// Settings' "connected agents" row: the server's state and a button to
/// manage connections in their own window.
struct ConnectedAgentsSummary: View {
    @State private var server = InboundMCPServer.shared
    @State private var store = InboundStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ConnectedAgentsStatusDot(status: server.status)
                Text(summary)
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.foreground)
                    .lineLimit(1)
                Spacer()
                Button("Manage…") { ConnectedAgentsWindow.shared.show() }
                    .controlSize(.small)
                    .font(WikiTheme.interface(size: 12))
                    .accessibilityIdentifier("connected-agents-manage")
            }
            Text("Let agents outside Catalog (Claude Code, Codex, any MCP client) read and change folders you choose.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .preferredColorScheme(WikiTheme.colorScheme)
    }

    private var summary: String {
        let count = store.connections.count
        let connections = count == 0 ? "no connections" : "\(count) connection\(count == 1 ? "" : "s")"
        switch server.status {
        case .off: return "Off · \(connections)"
        case .starting: return "Starting…"
        case .listening(let port): return "On · 127.0.0.1:\(port) · \(connections)"
        case .failed(let message): return message
        }
    }
}

struct ConnectedAgentsStatusDot: View {
    let status: InboundMCPServer.Status
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }
    private var color: Color {
        switch status {
        case .listening: .green
        case .failed: .red
        case .starting: .yellow
        case .off: WikiTheme.secondary.opacity(0.5)
        }
    }
}

/// The connected agents window: the server switch and port, connections,
/// their folders, tokens and activity.
@MainActor final class ConnectedAgentsWindow {
    static let shared = ConnectedAgentsWindow()
    private(set) var window: NSWindow?
    /// A token to show once, set when one is made.
    let model = ConnectedAgentsModel()

    func show() {
        if window == nil { build() }
        if AppState.isTesting { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
    }

    private func build() {
        let panel = CatalogWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 640),
                                  styleMask: [.titled, .fullSizeContentView, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "Connected Agents"
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 560, height: 480)
        let container = applyTerminalBackdrop(to: panel)
        // Its tint and blur follow theme changes, as the other windows' do.
        ThemeAppearance.follow(panel) { applyThemeBackdrop(to: $0) }
        let hosting = NSHostingView(rootView: ConnectedAgentsView(model: model))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        // The window keeps its size; long activity logs scroll.
        hosting.sizingOptions = []
        container.addSubview(hosting)
        let close = HoverCloseButton()
        close.onClick = { [weak panel] in panel?.close() }
        close.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(close)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            close.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            close.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            close.widthAnchor.constraint(equalToConstant: 22),
            close.heightAnchor.constraint(equalToConstant: 22),
        ])
        panel.center()
        window = panel
    }

    // MARK: Test mode

    static let valueFlags: Set<String> = ["--connected-agents-shot", "--connected-agents-shot-delay"]

    /// `--connected-agents` opens the window; `--connected-agents-reveal`
    /// makes a demo connection and shows its token and snippets;
    /// `--connected-agents-shot path.png` captures the window (and a sheet
    /// on it as `path-sheet.png`) after `--connected-agents-shot-delay`
    /// seconds (default 3).
    static func runScripting(args: [String]) {
        guard AppState.isTesting else { return }
        let shot = args.firstIndex(of: "--connected-agents-shot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        guard args.contains("--connected-agents") || args.contains("--connected-agents-reveal") || shot != nil else { return }
        shared.show()
        if args.contains("--connected-agents-reveal") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Shared Notes", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let made = InboundStore.shared.create(name: "Krea Bots", grants: [InboundGrant(path: folder.path, access: .readWrite)])
            shared.model.selected = made.connection.id
            shared.model.reveal = TokenReveal(connectionName: made.connection.name, token: made.token)
        }
        guard let shot else { return }
        let delay = args.firstIndex(of: "--connected-agents-shot-delay").flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil } ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let window = shared.window else { return }
            if let image = AppDelegate.windowImage(window) {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot))
            }
            if let sheet = window.attachedSheet ?? window.sheets.first, let image = AppDelegate.windowImage(sheet) {
                let path = (shot as NSString).deletingPathExtension + "-sheet.png"
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}

struct TokenReveal: Identifiable {
    let id = UUID()
    var connectionName: String
    var token: String
}

@MainActor @Observable final class ConnectedAgentsModel {
    var reveal: TokenReveal?
    var editing: ConnectionDraft?
    var selected: UUID?
}

struct ConnectionDraft: Identifiable {
    let id = UUID()
    var connectionID: UUID?
    var name: String
    var grants: [InboundGrant]
}

struct ConnectedAgentsView: View {
    @Bindable var model: ConnectedAgentsModel
    @State private var server = InboundMCPServer.shared
    @State private var store = InboundStore.shared
    @State private var portText = ""
    @State private var confirmRevoke: InboundStore.Connection?
    @State private var confirmRegenerate: InboundStore.Connection?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider().opacity(0.4)
            HStack(alignment: .top, spacing: 14) {
                connectionList
                    .frame(width: 200)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 18)
        .font(WikiTheme.interface(size: 12))
        .foregroundStyle(WikiTheme.foreground)
        .preferredColorScheme(WikiTheme.colorScheme)
        .onAppear {
            portText = String(store.port)
            if model.selected == nil { model.selected = store.connections.first?.id }
        }
        .sheet(item: $model.editing) { draft in
            ConnectionEditor(draft: draft) { result in
                if let id = result.connectionID {
                    store.update(id, name: result.name, grants: result.grants)
                } else {
                    let made = store.create(name: result.name, grants: result.grants)
                    model.selected = made.connection.id
                    model.reveal = TokenReveal(connectionName: made.connection.name, token: made.token)
                }
                model.editing = nil
            } cancel: { model.editing = nil }
        }
        .sheet(item: $model.reveal) { reveal in
            TokenRevealView(reveal: reveal, endpoint: server.endpoint) { model.reveal = nil }
        }
        .alert("Revoke “\(confirmRevoke?.name ?? "")”?", isPresented: Binding(get: { confirmRevoke != nil }, set: { if !$0 { confirmRevoke = nil } })) {
            Button("Revoke", role: .destructive) {
                if let id = confirmRevoke?.id { store.revoke(id); model.selected = store.connections.first?.id }
                confirmRevoke = nil
            }
            Button("Cancel", role: .cancel) { confirmRevoke = nil }
        } message: {
            Text("Its token stops working at once and its activity log is removed.")
        }
        .alert("Make a new token for “\(confirmRegenerate?.name ?? "")”?", isPresented: Binding(get: { confirmRegenerate != nil }, set: { if !$0 { confirmRegenerate = nil } })) {
            Button("New Token") {
                if let connection = confirmRegenerate, let token = store.regenerateToken(connection.id) {
                    model.reveal = TokenReveal(connectionName: connection.name, token: token)
                }
                confirmRegenerate = nil
            }
            Button("Cancel", role: .cancel) { confirmRegenerate = nil }
        } message: {
            Text("The old token stops working at once; update the agent's configuration with the new one.")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("connected agents")
                .font(WikiTheme.interface(size: 12))
                .foregroundStyle(WikiTheme.secondary)
            HStack(spacing: 10) {
                Toggle("Let agents connect to Catalog", isOn: Binding(get: { store.enabled }, set: { store.setEnabled($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("inbound-mcp-enabled")
                Spacer()
                Text("port")
                    .foregroundStyle(WikiTheme.secondary)
                TextField("", text: $portText)
                    .frame(width: 64)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit(applyPort)
                    .help("A fixed port, so agents' configurations keep working after Catalog restarts (1024–65535).")
            }
            HStack(spacing: 6) {
                ConnectedAgentsStatusDot(status: server.status)
                Text(statusLine)
                    .foregroundStyle(WikiTheme.secondary)
                    .textSelection(.enabled)
            }
            .font(WikiTheme.interface(size: 11.5))
            Text("Only apps on this Mac can connect (127.0.0.1). Each connection has its own token and only the folders you give it; everything it does is logged here.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusLine: String {
        switch server.status {
        case .off: return "Off. Turn it on to accept connections."
        case .starting: return "Starting…"
        case .listening(let port):
            let refused = store.refusedRequests > 0 ? " · refused \(store.refusedRequests) request\(store.refusedRequests == 1 ? "" : "s") with a wrong token" : ""
            return "Listening on http://127.0.0.1:\(port)\(InboundMCPServer.endpointPath)" + refused
        case .failed(let message): return message
        }
    }

    private func applyPort() {
        guard let port = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(port) else {
            portText = String(store.port)
            return
        }
        store.setPort(port)
    }

    // MARK: List

    private var connectionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(store.connections) { connection in
                        Button { model.selected = connection.id } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(connection.name)
                                    .font(WikiTheme.interface(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Text(lastUsed(connection))
                                    .font(WikiTheme.interface(size: 11))
                                    .foregroundStyle(WikiTheme.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(WikiTheme.wash.opacity(model.selected == connection.id ? 0.14 : 0.05),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if store.connections.isEmpty {
                        Text("No connections yet. Make one for each agent or service, with only the folders it needs.")
                            .font(WikiTheme.interface(size: 11))
                            .foregroundStyle(WikiTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            Button("New Connection…") {
                model.editing = ConnectionDraft(connectionID: nil, name: "", grants: [])
            }
            .controlSize(.small)
            .accessibilityIdentifier("connected-agents-new")
        }
    }

    private func lastUsed(_ connection: InboundStore.Connection) -> String {
        guard let date = connection.lastUsed else { return "never used" }
        return "used " + RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if let id = model.selected, let connection = store.connection(id) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(connection.name)
                        .font(WikiTheme.interface(size: 15, weight: .semibold))
                    Spacer()
                    Menu {
                        Button("Edit Name and Folders…") {
                            model.editing = ConnectionDraft(connectionID: connection.id, name: connection.name, grants: connection.grants)
                        }
                        Button("New Token…") { confirmRegenerate = connection }
                        Divider()
                        Button("Clear Activity") { store.clearActivity(connection.id) }
                        Button("Revoke…", role: .destructive) { confirmRevoke = connection }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize()
                }
                Text(detailLine(connection))
                    .font(WikiTheme.interface(size: 11))
                    .foregroundStyle(WikiTheme.secondary)
                    .textSelection(.enabled)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(InboundScope(grants: connection.grants).repos, id: \.grantID) { repo in
                        let grant = connection.grants.first { $0.id == repo.grantID }
                        HStack(spacing: 6) {
                            Image(systemName: repo.access == .readWrite ? "pencil" : "eye")
                                .frame(width: 14)
                                .foregroundStyle(WikiTheme.secondary)
                            Text(repo.name).font(WikiTheme.interface(size: 12, weight: .medium))
                            Text(repo.access == .readWrite ? "read & write" : "read only")
                                .foregroundStyle(WikiTheme.secondary)
                            if !repo.exists { Text("missing").foregroundStyle(.red) }
                            Spacer()
                        }
                        .help(grant?.path ?? "")
                    }
                    if connection.grants.isEmpty {
                        Text("No folders: this connection can't see anything yet.")
                            .foregroundStyle(WikiTheme.secondary)
                    }
                }
                .padding(10)
                .background(WikiTheme.wash.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("activity")
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .padding(.top, 4)
                ActivityList(entries: store.activity[connection.id] ?? [])
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("How it works")
                    .font(WikiTheme.interface(size: 13, weight: .semibold))
                Text("1. Make a connection and choose its folders, each read-only or read & write.\n2. Copy the configuration shown (Claude Code, Codex or any MCP client) into the agent.\n3. The agent can then list, read, search and, where allowed, edit those folders. Deletions go to the Trash, and notes you have open change in their tab as one undo step.")
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detailLine(_ connection: InboundStore.Connection) -> String {
        var parts = ["token …\(connection.tokenHint)"]
        parts.append(lastUsed(connection))
        if let client = connection.lastClient { parts.append(client) }
        return parts.joined(separator: " · ")
    }
}

/// The recent calls a connection made.
private struct ActivityList: View {
    let entries: [InboundStore.Activity]
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        if entries.isEmpty {
            Text("Nothing yet. Each call the agent makes shows here: the tool, the path and when.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: entry.ok ? "checkmark.circle" : "xmark.circle")
                                .foregroundStyle(entry.ok ? WikiTheme.secondary : Color.red)
                                .font(.system(size: 10))
                            Text(entry.tool)
                                .font(.system(size: 11, design: .monospaced))
                            Text(entry.path ?? "")
                                .font(WikiTheme.interface(size: 11))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Self.time.string(from: entry.time))
                                .font(WikiTheme.interface(size: 10.5))
                                .foregroundStyle(WikiTheme.secondary)
                        }
                        .help(entry.note ?? "")
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Name and folders for a new or existing connection.
private struct ConnectionEditor: View {
    let draft: ConnectionDraft
    let save: (ConnectionDraft) -> Void
    let cancel: () -> Void
    @State private var name = ""
    @State private var grants: [InboundGrant] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.connectionID == nil ? "New Connection" : "Edit \(draft.name)")
                .font(WikiTheme.interface(size: 15, weight: .semibold))
            TextField("Name", text: $name, prompt: Text("Krea Bots"))
                .textFieldStyle(.roundedBorder)
            Text("Folders it may use")
                .font(WikiTheme.interface(size: 12))
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                ForEach($grants) { $grant in
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                        Text((grant.path as NSString).lastPathComponent)
                            .lineLimit(1)
                            .help(grant.path)
                        Spacer()
                        Picker("", selection: $grant.access) {
                            Text("Read only").tag(InboundGrant.Access.readOnly)
                            Text("Read & write").tag(InboundGrant.Access.readWrite)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button { grants.removeAll { $0.id == grant.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain)
                    }
                }
                if grants.isEmpty {
                    Text("None yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
            .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Menu("Add Folder") {
                    let open = Self.openFolders.filter { folder in !grants.contains { $0.path == folder.path } }
                    if !open.isEmpty {
                        Section("Open in Catalog") {
                            ForEach(open, id: \.path) { folder in
                                Button(folder.lastPathComponent) { add(folder) }
                            }
                        }
                    }
                    Button("Choose Folder…") { choose() }
                }
                .fixedSize()
                Spacer()
            }
            Text("Folders start read-only. Hidden files and agent-memories folders inside them aren't shared.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(draft.connectionID == nil ? "Create" : "Save") {
                    save(ConnectionDraft(connectionID: draft.connectionID, name: name, grants: grants))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .font(WikiTheme.interface(size: 12))
        .onAppear { name = draft.name; grants = draft.grants }
    }

    /// Folders open as workspaces in Catalog's windows.
    static var openFolders: [URL] {
        guard let app = NSApp.delegate as? AppDelegate else { return [] }
        var seen: Set<String> = []
        return app.controllers.compactMap { $0.workspace?.root }.filter { seen.insert($0.path).inserted }
    }

    private func add(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        guard path != "/", !grants.contains(where: { $0.path == path }) else { return }
        grants.append(InboundGrant(path: path, access: .readOnly))
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Choose folders this connection may use."
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(add)
    }
}

/// A new token, shown once, with configurations to paste.
private struct TokenRevealView: View {
    let reveal: TokenReveal
    let endpoint: String
    let done: () -> Void
    @State private var copied: String?

    var body: some View {
        let snippets = InboundMCPServer.snippets(endpoint: endpoint, token: reveal.token)
        VStack(alignment: .leading, spacing: 12) {
            Text("Token for \(reveal.connectionName)")
                .font(WikiTheme.interface(size: 15, weight: .semibold))
            Text("Copy it now: Catalog keeps only a fingerprint of it and can't show it again. Anyone with it can use this connection's folders while the server is on.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            block("Token", reveal.token)
            block("Claude Code", snippets.claudeCode)
            block("MCP config (mcp.json, Claude Desktop, Cursor…)", snippets.mcpJSON)
            block("Codex", snippets.codex)
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .font(WikiTheme.interface(size: 12))
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(WikiTheme.interface(size: 12, weight: .medium))
                Spacer()
                Button(copied == title ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = title
                }
                .controlSize(.small)
            }
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
