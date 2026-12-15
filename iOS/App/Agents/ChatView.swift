import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import CatalogCore

/// One chat: the transcript (your messages right; agents' left, with
/// Markdown, tool activity, file-change chips and approval cards inline;
/// in a group each run of messages carries its agent's name), streaming as
/// it arrives, and the composer with attachments and @-completion.
struct ChatView: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var input = ComposerInput()
    @State private var attachments: [ChatAttachment] = []
    @State private var showingChange: ChatItem?
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var pickingDocument = false
    @State private var pickingFolderFile = false
    @State private var attachError: String?
    @State private var showingParticipants = false
    @State private var applied = false

    private var roster: [AgentProfile] { model.chats.agents }
    private var agents: [AgentProfile] { session.participants.compactMap { model.chats.agent($0) } }
    private var title: String {
        session.participants.isEmpty ? "Claude" : ChatLog.list(session.participants.map { session.name(of: $0, in: roster) })
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    let items = session.visibleItems
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if session.isGroup, let author = item.author, item.kind != .user,
                           index == 0 || items[index - 1].author != author || items[index - 1].kind == .user {
                            AuthorLabel(agent: model.chats.agent(author), name: session.name(of: author, in: roster))
                        }
                        ChatItemView(item: item, session: session, onOpen: open, onShowChange: { showingChange = $0 })
                            .id(item.id)
                    }
                    ForEach(session.suspendedThreads, id: \.key) { thread in
                        InterruptedRow(name: thread.agentID.map { session.name(of: $0, in: roster) } ?? "Claude") {
                            session.continueTurn(thread, context: model.turnContext())
                        } onDismiss: {
                            session.dismissContinue(thread)
                        }
                    }
                    ForEach(typingThreads, id: \.key) { thread in
                        TypingIndicator(agent: model.chats.agent(thread.agentID),
                                        name: thread.agentID.map { session.name(of: $0, in: roster) } ?? "Claude")
                    }
                    Color.clear.frame(height: 4).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.items.last?.text) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.items.count) {
                withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) { composerArea }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(session.customTitle ?? title).font(theme.interface(.headline, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(theme.interface(.caption2)).foregroundStyle(theme.secondary).lineLimit(1)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingParticipants = true } label: {
                    AgentAvatarStack(agents: agents, isGroup: session.isGroup, size: 30)
                }
                .accessibilityLabel("Chat Details")
                .accessibilityIdentifier("chat.details")
            }
        }
        .sheet(isPresented: $showingParticipants) {
            ChatDetailsSheet(session: session).environment(\.theme, theme).presentationDetents([.medium, .large])
        }
        .sheet(item: $showingChange) { item in
            if let change = item.change {
                ChangeSheet(itemID: item.id, change: change, session: session, onOpen: open)
                    .environment(\.theme, theme)
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $pickingFolderFile) {
            FolderFilePicker { path in
                addFolderFile(path)
            }
            .environment(\.theme, theme)
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in addPhoto(data, name: "Photo.jpg") }.ignoresSafeArea()
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, maxSelectionCount: 6, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { addPhoto(data, name: "Photo.jpg") }
                }
            }
        }
        .fileImporter(isPresented: $pickingDocument, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach(addDocument) }
        }
        .alert("Couldn’t Attach", isPresented: Binding(get: { attachError != nil }, set: { if !$0 { attachError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(attachError ?? "") }
        .onAppear {
            input.onSubmit = send
            model.chats.visibleChat = session.id
            model.chats.markRead(session)
            applyLaunchOptions()
        }
        .onDisappear {
            if model.chats.visibleChat == session.id { model.chats.visibleChat = nil }
        }
    }

    private var subtitle: String {
        if session.isGroup { return "\(session.participants.count) agents · \(ClaudeModel.named(session.model).name)" }
        let modelID = agents.first?.model.map { ClaudeModel.named($0).id } ?? session.model
        return ClaudeModel.named(modelID).name
    }

    /// Threads working that haven't started a visible reply yet.
    private var typingThreads: [ChatThread] {
        session.allThreads.filter { thread in
            guard thread.isRunning else { return false }
            guard let active = thread.activeItem, let item = session.items.last(where: { $0.id == active }) else { return true }
            return !(item.kind == .assistant && item.status == .running && !item.isPass) && item.kind != .permission
        }
    }

    // MARK: Composer

    private var composerArea: some View {
        VStack(spacing: 6) {
            if !suggestions.isEmpty {
                MentionSuggestions(suggestions: suggestions) { suggestion in
                    switch suggestion {
                    case .agent(let agent): input.replaceDraft(with: AgentMentions.completing(input.draft, with: agent.name))
                    case .file(let path):
                        if let partial = AgentMentions.partial(in: input.draft) {
                            input.replaceDraft(with: input.draft.replacingCharacters(in: partial.range, with: "`\(path)` "))
                        }
                        addFolderFile(path)
                    }
                }
            }
            if !attachments.isEmpty {
                AttachmentStrip(attachments: attachments) { removed in attachments.removeAll { $0.id == removed.id } }
            }
            HStack(alignment: .bottom, spacing: 0) {
                Menu {
                    Button { pickingPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { takingPhoto = true } label: { Label("Camera", systemImage: "camera") }
                    }
                    if model.folder.root != nil {
                        Button { pickingFolderFile = true } label: { Label("From This Folder…", systemImage: "folder") }
                            .accessibilityIdentifier("attach.folder")
                    }
                    Button { pickingDocument = true } label: { Label("Files…", systemImage: "doc") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .frame(width: 40, height: 40)
                        .glassEffect(.regular, in: Circle())
                }
                .accessibilityLabel("Attach")
                .accessibilityIdentifier("composer.attach")
                .padding(.leading, 12)
                .padding(.bottom, 10)
                Composer(input: input, placeholder: placeholder, isResponding: session.isResponding,
                         onSend: send, onStop: session.stop, hasAttachments: !attachments.isEmpty)
            }
        }
    }

    private var placeholder: String {
        switch session.participants.count {
        case 0: "Message Claude…"
        case 1: "Message \(session.name(of: session.participants[0], in: roster))…"
        default: "Message the group…"
        }
    }

    enum Suggestion: Hashable {
        case agent(AgentProfile)
        case file(String)
    }

    /// While an "@name" is being typed: the chat's agents, then folder files.
    private var suggestions: [Suggestion] {
        guard let partial = AgentMentions.partial(in: input.draft) else { return [] }
        let names = AgentMentions.completions(for: partial.query, among: agents.map(\.name))
        var result = names.compactMap { name in agents.first { $0.name == name } }.map(Suggestion.agent)
        if partial.query.count >= 2, let root = model.folder.root {
            let scope = FileScope(root: root)
            let files = CoordinatedFiles.search(partial.query, in: root, limit: 4).filter { !$0.isDirectory }
            result += files.map { .file(scope.relativePath(of: $0.url)) }
        }
        return Array(result.prefix(6))
    }

    private func send() {
        let text = input.draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        input.draft = ""
        let sending = attachments
        attachments = []
        session.send(text, attachments: sending, context: model.turnContext())
        model.background.requestNotificationsIfNeeded()
    }

    private func open(_ path: String) {
        model.showInFiles(path)
    }

    // MARK: Attachments

    private func addPhoto(_ data: Data, name: String) {
        // Kept downscaled: what Claude sees, and enough for the transcript.
        guard let jpeg = AgentImage.jpeg(data, maxSide: 2048) else { attachError = "That photo couldn’t be read."; return }
        do {
            let url = try model.chats.storeAttachment(jpeg, name: name)
            attachments.append(ChatAttachment(url: url, kind: .image))
        } catch {
            attachError = error.localizedDescription
        }
    }

    private func addFolderFile(_ path: String) {
        guard let root = model.folder.root, let url = try? FileScope(root: root).resolve(path, allowRoot: false) else { return }
        guard !attachments.contains(where: { $0.folderPath == path }) else { return }
        attachments.append(ChatAttachment(url: url, kind: ChatAttachment.kind(of: url), folderPath: path))
    }

    /// A file from outside the folder: copied into the app's attachments.
    private func addDocument(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        if let root = model.folder.root, FileScope(root: root).contains(url) {
            addFolderFile(FileScope(root: root).relativePath(of: url))
            return
        }
        do {
            let data = try CoordinatedFiles.read(url)
            guard data.count <= 30_000_000 else { attachError = "\(url.lastPathComponent) is too large to attach."; return }
            if ChatAttachment.kind(of: url) == .image { addPhoto(data, name: url.lastPathComponent); return }
            let stored = try model.chats.storeAttachment(data, name: url.lastPathComponent)
            attachments.append(ChatAttachment(url: stored, kind: ChatAttachment.kind(of: url)))
        } catch {
            attachError = error.localizedDescription
        }
    }

    /// `-draft`, `-attach` and `-send` (test mode).
    private func applyLaunchOptions() {
        guard !applied, model.options.testMode else { return }
        applied = true
        if let draft = model.options.draft { input.replaceDraft(with: draft) }
        if let attach = model.options.attach { addFolderFile(attach) }
        let sends = model.options.sends
        guard !sends.isEmpty else { return }
        Task {
            for text in sends {
                try? await Task.sleep(for: .milliseconds(600))
                while session.isResponding { try? await Task.sleep(for: .milliseconds(200)) }
                input.replaceDraft(with: text)
                send()
            }
        }
    }
}

// MARK: - Transcript pieces

struct AuthorLabel: View {
    let agent: AgentProfile?
    let name: String
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            AgentAvatar(agent: agent, size: 20)
            Text(name).font(theme.interface(.caption, weight: .semibold)).foregroundStyle(theme.secondary)
        }
        .padding(.top, 4)
        .accessibilityIdentifier("chat.author.\(name)")
    }
}

struct ChatItemView: View {
    let item: ChatItem
    let session: ChatSession
    let onOpen: (String) -> Void
    let onShowChange: (ChatItem) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        switch item.kind {
        case .user:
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
                            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("chat.user")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                MarkdownBlocksView(blocks: MarkdownBlocks.parse(item.text), compact: true)
                    .padding(.vertical, 2)
                    .padding(.trailing, 24)
                    .accessibilityIdentifier("chat.assistant")
                if item.status == .done {
                    let files = FileMentions.paths(in: item.text, root: model.folder.root)
                    if !files.isEmpty {
                        FlowChips(paths: files, onOpen: onOpen)
                    }
                }
            }
        case .tool:
            ToolRow(item: item, onOpen: onOpen, onShowChange: onShowChange)
        case .permission:
            PermissionCard(item: item) { answer in session.resolvePermission(item.id, answer) }
        case .error:
            ErrorRow(item: item, session: session)
        }
    }
}

struct ToolRow: View {
    let item: ChatItem
    let onOpen: (String) -> Void
    let onShowChange: (ChatItem) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { if let path = item.path { onOpen(path) } } label: {
                HStack(spacing: 8) {
                    Group {
                        switch item.status {
                        case .running: ProgressView().controlSize(.mini)
                        case .done: Image(systemName: "checkmark.circle")
                        case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(theme.danger)
                        }
                    }
                    .frame(width: 16)
                    Text(item.text).lineLimit(2)
                    if item.path != nil { Image(systemName: "chevron.right").font(.caption2) }
                }
                .font(theme.interface(.footnote))
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.fill, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(item.path == nil)
            .accessibilityIdentifier("chat.tool")
            if let change = item.change {
                Button { onShowChange(item) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: change.undone == true ? "arrow.uturn.backward.circle" : "doc.badge.ellipsis")
                        Text(chipLabel(change)).lineLimit(1)
                    }
                    .font(theme.interface(.caption, weight: .medium))
                    .foregroundStyle(change.undone == true ? theme.dim : theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .overlay(Capsule().stroke(theme.hairline))
                }
                .buttonStyle(.plain)
                .padding(.leading, 24)
                .accessibilityIdentifier("chat.change")
            }
        }
    }

    /// The tool row already names the file: the chip says what changed.
    private func chipLabel(_ change: FileChange) -> String {
        if change.undone == true { return "Undone" }
        let lines = change.diff(context: 0)
        let added = lines.filter { $0.kind == .added }.count, removed = lines.filter { $0.kind == .removed }.count
        switch change.kind {
        case .created: return "New file · \(added) line\(added == 1 ? "" : "s") · Review or undo"
        case .edited: return "+\(added) −\(removed) · Review or undo"
        case .moved: return "Review or undo the move"
        }
    }
}

/// An agent asks before doing something risky: what, the exact path, why,
/// and Allow once / Always allow (the narrow rule spelled out) / Deny with
/// a note. Never times out; stopping the turn answers it as stopped.
struct PermissionCard: View {
    let item: ChatItem
    let onAnswer: (PermissionAnswer) -> Void
    @Environment(\.theme) private var theme
    @State private var denying = false
    @State private var note = ""
    @State private var showingFull = false

    var body: some View {
        if let ask = item.permission {
            VStack(alignment: .leading, spacing: 10) {
                Label(ask.title, systemImage: item.status == .running ? "hand.raised.fill" : item.status == .done ? "checkmark.shield" : "xmark.shield")
                    .font(theme.interface(.subheadline, weight: .semibold))
                    .foregroundStyle(item.status == .running ? Color.orange : theme.foreground)
                Text(ask.subject)
                    .font(theme.mono(.footnote))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(theme.codeBlockBackground, in: RoundedRectangle(cornerRadius: 8))
                if !ask.reason.isEmpty {
                    Text(ask.reason).font(theme.interface(.footnote)).foregroundStyle(theme.secondary)
                }
                DisclosureGroup("Show request", isExpanded: $showingFull) {
                    Text(ask.full).font(theme.mono(.caption2)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(theme.interface(.caption))
                .tint(theme.secondary)
                if item.status == .running {
                    HStack(spacing: 8) {
                        Button("Allow Once") { onAnswer(.allowOnce) }
                            .buttonStyle(.glassProminent)
                            .accessibilityIdentifier("permission.allow")
                        if let rule = ask.suggestion {
                            Button("Always Allow") { onAnswer(.always(rule)) }
                                .buttonStyle(.glass)
                                .accessibilityIdentifier("permission.always")
                        }
                        Button("Deny…", role: .destructive) { denying = true }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("permission.deny")
                    }
                    .font(theme.interface(.subheadline, weight: .medium))
                    if let rule = ask.suggestion {
                        Text("Always: \(rule.label), for this agent in this folder.")
                            .font(theme.interface(.caption2)).foregroundStyle(theme.dim)
                    }
                } else if let detail = item.detail {
                    Text(detail).font(theme.interface(.caption, weight: .medium))
                        .foregroundStyle(item.status == .done ? theme.secondary : theme.danger)
                        .accessibilityIdentifier("permission.outcome")
                }
            }
            .padding(12)
            .background(theme.fill, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(item.status == .running ? Color.orange.opacity(0.6) : theme.hairline))
            .padding(.trailing, 24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("permission.card")
            .alert("Deny", isPresented: $denying) {
                TextField("Note for the agent (optional)", text: $note)
                Button("Deny", role: .destructive) { onAnswer(.deny(note: note)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The agent is told you declined, with your note.")
            }
        }
    }
}

struct ErrorRow: View {
    let item: ChatItem
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(item.text, systemImage: "exclamationmark.triangle")
                .font(theme.interface(.footnote))
                .foregroundStyle(theme.danger)
                .accessibilityIdentifier("chat.error")
            HStack(spacing: 8) {
                if item.needsKey {
                    Button("Open Settings") { model.showSettings = true }.buttonStyle(.glass)
                }
                if item.retryThread != nil, let thread = item.retryThread.flatMap(session.thread(key:)), thread.lifecycle.canRetry {
                    Button("Retry") { session.retry(item, context: model.turnContext()) }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("chat.retry")
                }
            }
            .font(theme.interface(.caption, weight: .medium))
        }
        .padding(.vertical, 4)
    }
}

struct InterruptedRow: View {
    let name: String
    let onContinue: () -> Void
    let onDismiss: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onContinue) {
                Label("\(name) was interrupted — tap to continue", systemImage: "arrow.clockwise.circle")
                    .font(theme.interface(.footnote, weight: .medium))
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("chat.continue")
            Button(action: onDismiss) { Image(systemName: "xmark").font(.caption) }
                .buttonStyle(.plain)
                .foregroundStyle(theme.dim)
                .accessibilityLabel("Dismiss")
        }
        .padding(.vertical, 4)
    }
}

struct TypingIndicator: View {
    let agent: AgentProfile?
    var name: String = "Claude"
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            AgentAvatar(agent: agent, size: 22)
            Image(systemName: "ellipsis")
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.fill, in: Capsule())
        }
        .accessibilityLabel("\(name) is working")
    }
}

/// Files a reply names that exist in the folder: tap to open in Files.
struct FlowChips: View {
    let paths: [String]
    let onOpen: (String) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(paths, id: \.self) { path in
                    Button { onOpen(path) } label: {
                        Label((path as NSString).lastPathComponent, systemImage: "doc.text")
                            .font(theme.interface(.caption, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(theme.fill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.accent)
                    .accessibilityIdentifier("chat.file.\(path)")
                }
            }
        }
    }
}

enum FileMentions {
    private static let pattern = try! NSRegularExpression(pattern: #"(?:`([^`\n]+\.[A-Za-z0-9]{1,8})`|\*\*([^*\n]+\.[A-Za-z0-9]{1,8})\*\*|\*([^*\n]+\.[A-Za-z0-9]{1,8})\*)"#)

    /// Paths in backticks or emphasis that name files in the folder.
    static func paths(in text: String, root: URL?) -> [String] {
        guard let root else { return [] }
        let scope = FileScope(root: root)
        var found: [String] = []
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            for group in 1...3 {
                guard let range = Range(match.range(at: group), in: text) else { continue }
                let path = String(text[range])
                if !found.contains(path), let url = try? scope.resolve(path, allowRoot: false), CoordinatedFiles.exists(url) {
                    found.append(scope.relativePath(of: url))
                }
            }
        }
        return Array(found.prefix(4))
    }
}

struct AttachmentStrip: View {
    let attachments: [ChatAttachment]
    var onRemove: ((ChatAttachment) -> Void)?
    var onOpen: ((String) -> Void)?
    @Environment(\.theme) private var theme

    var body: some View {
        if onRemove == nil {
            // In the transcript: beside the user's bubble, on the right.
            HStack(spacing: 8) {
                Spacer(minLength: 48)
                tiles
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { tiles }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
            }
            .scrollClipDisabled()
        }
    }

    private var tiles: some View {
                ForEach(attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if attachment.kind == .image {
                                AttachmentThumbnail(url: attachment.url)
                            } else {
                                Label(attachment.name, systemImage: attachment.kind == .pdf ? "doc.richtext" : "doc.text")
                                    .font(theme.interface(.caption, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .frame(height: 56)
                                    .background(theme.fill, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .onTapGesture { if let path = attachment.folderPath { onOpen?(path) } }
                        if let onRemove {
                            Button { onRemove(attachment) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .offset(x: 6, y: -6)
                            .accessibilityLabel("Remove \(attachment.name)")
                        }
                    }
                    .accessibilityIdentifier("attachment.\(attachment.name)")
                }
    }
}

struct AttachmentThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.gray.opacity(0.2) }
        }
        .frame(width: 72, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: url) { image = await Task.detached { ImageLoading.downsampled(url, maxPixels: 300) }.value }
    }
}

struct MentionSuggestions: View {
    let suggestions: [ChatView.Suggestion]
    let onPick: (ChatView.Suggestion) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions, id: \.self) { suggestion in
                Button { onPick(suggestion) } label: {
                    HStack(spacing: 10) {
                        switch suggestion {
                        case .agent(let agent):
                            AgentAvatar(agent: agent, size: 24)
                            Text(agent.name).font(theme.interface(.callout, weight: .medium))
                        case .file(let path):
                            Image(systemName: "doc.text").frame(width: 24)
                            Text(path).font(theme.interface(.callout)).lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mention.suggestion")
            }
        }
        .padding(.vertical, 4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 12)
    }
}

// MARK: - Sheets

/// What one tool call changed: the diff, Open in Files, and Undo (only
/// while the file is still as the agent left it).
struct ChangeSheet: View {
    let itemID: UUID
    let change: FileChange
    let session: ChatSession
    let onOpen: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    private var current: FileChange { session.items.first { $0.id == itemID }?.change ?? change }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if current.kind == .moved {
                        Text("Moved from \(current.from ?? "") to \(current.path).").padding()
                    }
                    ForEach(current.diff()) { line in
                        Text(prefix(line) + line.text)
                            .font(theme.mono(.caption))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 1)
                            .foregroundStyle(line.kind == .gap ? theme.dim : theme.foreground)
                            .background(background(line))
                    }
                }
                .textSelection(.enabled)
            }
            .navigationTitle(current.summary)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Open in Files") {
                        dismiss()
                        onOpen(current.path)
                    }
                    Spacer()
                    Button("Undo This Change", role: .destructive) { undo() }
                        .disabled(current.undoProblem(in: model.agentScope) != nil)
                        .accessibilityIdentifier("change.undo")
                }
            }
            .safeAreaInset(edge: .top) {
                if let problem = problem ?? current.undoProblem(in: model.agentScope), current.undone != true {
                    Text(problem).font(theme.interface(.caption)).foregroundStyle(theme.secondary).padding(8)
                }
            }
        }
    }

    private func prefix(_ line: FileChange.DiffLine) -> String {
        switch line.kind {
        case .added: "+ "
        case .removed: "− "
        case .same: "  "
        case .gap: "⋯ "
        }
    }

    private func background(_ line: FileChange.DiffLine) -> Color {
        switch line.kind {
        case .added: .green.opacity(0.16)
        case .removed: .red.opacity(0.16)
        default: .clear
        }
    }

    private func undo() {
        do {
            try session.undoChange(of: itemID, scope: model.agentScope)
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Who's in the chat (add or remove agents, open their profiles), its model, and its name.
struct ChatDetailsSheet: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.chats.agents) { agent in
                        Button {
                            if session.participants.contains(agent.id) {
                                session.removeParticipant(agent.id)
                            } else if let root = model.folder.root {
                                session.addParticipant(agent.id, workspace: root)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                AgentAvatar(agent: agent, size: 32)
                                VStack(alignment: .leading) {
                                    Text(agent.name).foregroundStyle(theme.foreground)
                                    Text(agent.tagline).font(theme.interface(.caption)).foregroundStyle(theme.secondary).lineLimit(1)
                                }
                                Spacer()
                                if session.participants.contains(agent.id) { Image(systemName: "checkmark").foregroundStyle(theme.accent) }
                            }
                        }
                        .accessibilityIdentifier("details.agent.\(agent.name)")
                    }
                } header: {
                    Text("Agents in This Chat")
                } footer: {
                    Text("A message goes to the agents it @mentions, else to everyone. Agents hand work to each other the same way.")
                }
                Section("Model") {
                    Picker("Model", selection: Binding(get: { session.model }, set: { session.model = $0 })) {
                        ForEach(ClaudeModel.all) { Text($0.name).tag($0.id) }
                    }
                }
                Section {
                    Button(session.pinned ? "Unpin" : "Pin") { session.pinned.toggle() }
                }
            }
            .navigationTitle("Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Pick a file in the folder to attach (agents get its path to read).
struct FolderFilePicker: View {
    let onPick: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [String] = []

    var body: some View {
        NavigationStack {
            List(results, id: \.self) { path in
                Button {
                    dismiss()
                    onPick(path)
                } label: {
                    Label(path, systemImage: "doc.text").foregroundStyle(theme.foreground)
                }
                .accessibilityIdentifier("folderFile.\(path)")
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a file")
            .navigationTitle("Attach from Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task(id: query) { await search() }
        }
    }

    private func search() async {
        guard let root = model.folder.root else { return }
        let query = query
        results = await Task.detached {
            let scope = FileScope(root: root)
            if query.isEmpty {
                let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                options: [.skipsHiddenFiles, .skipsPackageDescendants])
                var paths: [String] = []
                while let url = enumerator?.nextObject() as? URL, paths.count < 200 {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                    paths.append(scope.relativePath(of: url))
                }
                return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            return CoordinatedFiles.search(query, in: root, limit: 100).filter { !$0.isDirectory }.map { scope.relativePath(of: $0.url) }
        }.value
    }
}

/// The camera, for a photo to attach.
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.9) { parent.onImage(data) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
