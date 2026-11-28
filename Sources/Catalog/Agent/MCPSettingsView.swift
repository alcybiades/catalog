import SwiftUI
import AppKit

/// The integrations section of Settings: MCP servers the assistant can use,
/// each with an on/off switch, its connection state, and sign-in.
struct MCPSettingsView: View {
    @State private var store = MCPStore.shared
    @State private var editing: MCPDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.servers.isEmpty {
                Text("Add MCP servers to give the assistant more tools, such as Krea for generating images and video.")
                    .font(WikiTheme.interface(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.servers) { server in
                            row(server)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 168)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if !store.servers.contains(where: { $0.url == MCPServer.krea().url }) {
                    Button("Add Krea") { editing = MCPDraft(server: .krea(), isNew: true) }
                        .help("Krea’s image and video generation (\(MCPServer.krea().url)); sign in with your Krea account.")
                }
                Menu("Add Server") {
                    Button("Remote Server (HTTP)…") { editing = MCPDraft(server: MCPServer(name: "", transport: .http), isNew: true) }
                    Button("Remote Server (SSE)…") { editing = MCPDraft(server: MCPServer(name: "", transport: .sse), isNew: true) }
                    Button("Local Command…") { editing = MCPDraft(server: MCPServer(name: "", transport: .stdio), isNew: true) }
                }
                .fixedSize()
                Spacer()
            }
            .controlSize(.small)
            .font(WikiTheme.interface(size: 12))
            Text("Used by Claude and Codex, and by the Claude API for remote servers. Codex can’t use SSE servers.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .preferredColorScheme(WikiTheme.colorScheme)
        .onAppear { store.checkAll() }
        .sheet(item: $editing) { draft in
            MCPServerEditor(draft: draft) { server, secrets in
                store.upsert(server, secrets: secrets)
                editing = nil
                store.check(server.id)
                // Krea and other OAuth servers: offer sign-in straight away.
                if draft.isNew, server.isRemote, server.headerNames.isEmpty { store.signIn(server.id) }
            } cancel: { editing = nil }
        }
    }

    private func row(_ server: MCPServer) -> some View {
        let status = store.status[server.id] ?? .unknown
        let signedIn = store.signedIn.contains(server.id)
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { server.enabled }, set: { store.setEnabled($0, for: server.id); if $0 { store.check(server.id) } }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(server.enabled ? "On: the assistant can use it" : "Off")
            VStack(alignment: .leading, spacing: 1) {
                Text(server.name)
                    .font(WikiTheme.interface(size: 13, weight: .medium))
                    .foregroundStyle(WikiTheme.foreground)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    statusDot(status)
                    Text(statusLine(server, status, signedIn: signedIn))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .help(helpText(server, status))
            }
            .opacity(server.enabled ? 1 : 0.55)
            Spacer(minLength: 4)
            if server.isRemote && server.enabled {
                if status == .signingIn {
                    ProgressView().controlSize(.small)
                } else if signedIn {
                    Button("Sign Out") { store.signOut(server.id) }
                } else if status == .needsSignIn || (server.headerNames.isEmpty && !isConnected(status)) {
                    Button("Sign In") { store.signIn(server.id) }
                        .help("Sign in with your browser; the token is kept in your Keychain")
                }
            }
            Menu {
                Button("Edit…") { editing = MCPDraft(server: server, isNew: false) }
                Button("Check Connection") { store.check(server.id) }
                if case .connected(let tools) = status, !tools.isEmpty {
                    Menu("Tools") { ForEach(tools, id: \.self) { Text($0) } }
                }
                Divider()
                Button("Remove", role: .destructive) { store.remove(server.id) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .foregroundStyle(WikiTheme.secondary)
            .fixedSize()
        }
        .controlSize(.small)
        .font(WikiTheme.interface(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func isConnected(_ status: MCPStore.Status) -> Bool {
        if case .connected = status { return true }
        return false
    }

    private func statusLine(_ server: MCPServer, _ status: MCPStore.Status, signedIn: Bool) -> String {
        let place = server.isRemote ? (URL(string: server.url)?.host() ?? server.url) : (server.command as NSString).lastPathComponent
        let summary = status.summary
        if summary.isEmpty { return signedIn ? "\(place) · signed in" : place }
        return "\(place) · \(summary)"
    }

    private func helpText(_ server: MCPServer, _ status: MCPStore.Status) -> String {
        var lines = [server.isRemote ? server.url : ([server.command] + server.arguments).joined(separator: " ")]
        if case .connected(let tools) = status, !tools.isEmpty { lines.append("Tools: " + tools.joined(separator: ", ")) }
        if case .failed(let message) = status { lines.append(message) }
        return lines.joined(separator: "\n")
    }

    private func statusDot(_ status: MCPStore.Status) -> some View {
        let color: Color
        switch status {
        case .connected: color = .green
        case .needsSignIn, .signingIn: color = .orange
        case .failed: color = WikiTheme.danger
        case .unknown, .checking: color = WikiTheme.dim
        }
        return Circle().fill(color).frame(width: 6, height: 6)
    }
}

/// A server being added or edited, with its secrets as editable text.
struct MCPDraft: Identifiable {
    let id = UUID()
    var server: MCPServer
    var isNew: Bool
}

private struct MCPServerEditor: View {
    let draft: MCPDraft
    let save: (MCPServer, MCPSecrets) -> Void
    let cancel: () -> Void

    @State private var name = ""
    @State private var transport: MCPServer.Transport = .http
    @State private var url = ""
    @State private var command = ""
    @State private var arguments = ""
    @State private var pairs = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "Add MCP Server" : "Edit \(draft.server.name)")
                .font(WikiTheme.interface(size: 15, weight: .semibold))
            Form {
                TextField("Name", text: $name, prompt: Text("Krea"))
                Picker("Type", selection: $transport) {
                    ForEach(MCPServer.Transport.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if transport == .stdio {
                    TextField("Command", text: $command, prompt: Text("npx"))
                    TextField("Arguments", text: $arguments, prompt: Text("-y @scope/server --flag \"a value\""))
                } else {
                    TextField("URL", text: $url, prompt: Text("https://example.com/mcp"))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(transport == .stdio ? "Environment (one KEY=value per line)" : "Headers (one Name: value per line, optional)")
                        .font(WikiTheme.interface(size: 12))
                    TextEditor(text: $pairs)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(height: 64)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(WikiTheme.wash.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    Text(transport == .stdio ? "Values are kept in your Keychain."
                         : "Values are kept in your Keychain. Servers that use OAuth (like Krea) need no header: save, then Sign In. For Krea you can instead add “Authorization: Bearer <API token>”.")
                        .font(WikiTheme.interface(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(draft.isNew ? "Add" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear(perform: load)
    }

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if transport == .stdio { return !command.trimmingCharacters(in: .whitespaces).isEmpty }
        return URL(string: url.trimmingCharacters(in: .whitespaces)).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil } != nil
    }

    private func load() {
        let server = draft.server
        name = server.name
        transport = server.transport
        url = server.url
        command = server.command
        arguments = server.arguments.map(MCPArguments.quote).joined(separator: " ")
        guard !draft.isNew else { return }
        let secrets = MCPKeychain.secrets(server.id)
        pairs = server.isRemote
            ? server.headerNames.compactMap { name in secrets.headers[name].map { "\(name): \($0)" } }.joined(separator: "\n")
            : server.environmentNames.compactMap { name in secrets.environment[name].map { "\(name)=\($0)" } }.joined(separator: "\n")
    }

    private func commit() {
        var server = draft.server
        server.name = name.trimmingCharacters(in: .whitespaces)
        server.transport = transport
        var secrets = MCPSecrets()
        let parsed = MCPArguments.pairs(pairs, separator: transport == .stdio ? "=" : ":")
        if transport == .stdio {
            server.command = command.trimmingCharacters(in: .whitespaces)
            server.arguments = MCPArguments.split(arguments)
            server.url = ""
            server.headerNames = []
            server.environmentNames = parsed.map(\.0)
            secrets.environment = Dictionary(parsed, uniquingKeysWith: { _, last in last })
        } else {
            server.url = url.trimmingCharacters(in: .whitespaces)
            server.command = ""
            server.arguments = []
            server.environmentNames = []
            server.headerNames = parsed.map(\.0)
            secrets.headers = Dictionary(parsed, uniquingKeysWith: { _, last in last })
        }
        save(server, secrets)
    }
}

/// Parsing the editor's text fields.
enum MCPArguments {
    /// Shell-style words: spaces separate, quotes and backslashes group.
    static func split(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var started = false
        for character in line {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" && quote != "'" { escaped = true; started = true; continue }
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            if character == "\"" || character == "'" { quote = character; started = true; continue }
            if character.isWhitespace {
                if started || !current.isEmpty { words.append(current); current = ""; started = false }
                continue
            }
            current.append(character)
            started = true
        }
        if started || !current.isEmpty { words.append(current) }
        return words
    }

    static func quote(_ word: String) -> String {
        guard word.isEmpty || word.contains(where: { $0.isWhitespace || "\"'\\".contains($0) }) else { return word }
        return "\"" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// `Name: value` or `KEY=value` lines, in order.
    static func pairs(_ text: String, separator: Character) -> [(String, String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let index = line.firstIndex(of: separator) else { return nil }
            let name = line[..<index].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : (name, value)
        }
    }
}
