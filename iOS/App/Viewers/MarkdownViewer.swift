import SwiftUI
import CatalogCore

/// Markdown and plain-text notes: a rendered reader (headings, lists, task
/// checkboxes that toggle in the file, quotes, code, tables, images) and a
/// plain editor. Saves go through file coordination and refuse to
/// overwrite a change made elsewhere (iCloud, the Mac, an agent) since the
/// note was loaded; outside changes reload the reader live.
struct MarkdownViewer: FileViewer {
    static let identifier = "markdown"
    static let kinds: Set<FileKind> = [.markdown, .text]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(MarkdownNoteView(file: file))
    }
}

struct MarkdownNoteView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var text = ""
    /// The bytes last read or written: saves require the file still holds them.
    @State private var loadedData: Data?
    @State private var blocks: [MarkdownBlocks.Block] = []
    @State private var editing = false
    @State private var draft = ""
    @State private var presenter: FilePresenter?
    @State private var conflict = false
    @State private var failure: String?
    @State private var loaded = false

    private var isMarkdown: Bool { file.kind == .markdown }

    var body: some View {
        Group {
            if editing {
                TextEditor(text: $draft)
                    .font(theme.body())
                    .foregroundStyle(theme.foreground)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("markdown.editor")
            } else if isMarkdown {
                ScrollView {
                    MarkdownBlocksView(blocks: blocks, baseURL: file.url.deletingLastPathComponent(), scope: file.scope,
                                       onToggleTask: toggleTask)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("markdown.reader")
            } else {
                ScrollView {
                    Text(text).font(theme.mono(.callout)).foregroundStyle(theme.foreground).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            }
        }
        .overlay {
            if loaded, !editing, text.isEmpty {
                ContentUnavailableView("Empty Note", systemImage: "square.and.pencil", description: Text("Tap Edit to start writing."))
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if editing {
                    Button("Done") { save() }
                        .accessibilityIdentifier("markdown.done")
                } else {
                    Button("Edit") { startEditing() }
                        .accessibilityIdentifier("markdown.edit")
                }
            }
        }
        .task(id: file.url) { await load(openEditorIfEmpty: true) }
        .onAppear {
            presenter = FilePresenter(url: file.url) {
                Task { if !editing { await load(openEditorIfEmpty: false) } }
            }
        }
        .onDisappear {
            presenter?.stop()
            presenter = nil
            if editing, draft != text { save() }
        }
        .alert("Changed Elsewhere", isPresented: $conflict) {
            Button("Keep My Version", role: .destructive) { save(force: true) }
            Button("Use the File’s Version") { Task { editing = false; await load(openEditorIfEmpty: false) } }
        } message: {
            Text("“\(file.name)” changed on disk while you were editing (in iCloud, on the Mac, or by an agent).")
        }
        .alert("Couldn’t Save", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func load(openEditorIfEmpty: Bool) async {
        let url = file.url
        let result = await Task.detached(priority: .userInitiated) { Result { try CoordinatedFiles.read(url) } }.value
        switch result {
        case .success(let data):
            let string = String(decoding: data, as: UTF8.self)
            loadedData = data
            text = string
            blocks = MarkdownBlocks.parse(string)
            loaded = true
            if openEditorIfEmpty, string.isEmpty { startEditing() }
        case .failure(let error):
            failure = error.localizedDescription
        }
    }

    private func startEditing() {
        draft = text
        editing = true
    }

    private func save(force: Bool = false) {
        let updated = draft
        guard updated != text || force else { editing = false; return }
        write(updated, force: force) { editing = false }
    }

    private func toggleTask(line: Int, checked: Bool) {
        guard let updated = TaskList.toggled(text, line: line, checked: checked) else { return }
        // Show it at once; the write confirms (or reverts on a conflict).
        let previous = text
        text = updated
        blocks = MarkdownBlocks.parse(updated)
        write(updated, force: false, revert: previous) {}
    }

    private func write(_ updated: String, force: Bool, revert: String? = nil, then: @escaping () -> Void) {
        let url = file.url
        let expected = force ? nil : loadedData
        let data = Data(updated.utf8)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try CoordinatedFiles.write(data, to: url, expected: expected) }
            }.value
            switch result {
            case .success:
                loadedData = data
                text = updated
                blocks = MarkdownBlocks.parse(updated)
                then()
            case .failure(is CoordinatedFiles.Conflict):
                if let revert { text = revert; blocks = MarkdownBlocks.parse(revert); await load(openEditorIfEmpty: false) }
                else { conflict = true }
            case .failure(let error):
                if let revert { text = revert; blocks = MarkdownBlocks.parse(revert) }
                failure = error.localizedDescription
            }
        }
    }
}
