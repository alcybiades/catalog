import SwiftUI
import CatalogCore

/// One folder of the picked tree: its items (folders first, sorted by the
/// user's choice), name search through everything below it, pull to
/// refresh, iCloud download state, and file management (new note, new
/// folder, rename, move, delete with confirmation). Everything goes
/// through file coordination, and the list follows changes made elsewhere.
struct FolderView: View {
    let folder: URL
    let root: URL
    @Binding var path: [FilesRoute]

    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var entries: [FileEntry] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var results: [FileEntry] = []
    @State private var presenter: FilePresenter?
    @State private var prompt: NamePrompt?
    @State private var promptText = ""
    @State private var deleting: FileEntry?
    @State private var moving: FileEntry?
    @State private var failure: String?

    private var scope: FileScope { FileScope(root: root) }
    private var isRoot: Bool { folder.standardizedFileURL.path == root.standardizedFileURL.path }
    private var title: String { isRoot ? root.lastPathComponent : folder.lastPathComponent }

    var body: some View {
        @Bindable var settings = model.settings
        List {
            if !query.isEmpty {
                Section {
                    ForEach(results) { row($0, showPath: true) }
                } header: {
                    Text(results.isEmpty ? "No matches" : "Matches in \(title)")
                }
            } else {
                ForEach(settings.fileSort.sorted(entries)) { row($0, showPath: false) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Room for the section indicator (shown at the root) over the last rows.
        .contentMargins(.bottom, isRoot ? 64 : 0, for: .scrollContent)
        .overlay {
            if loaded, entries.isEmpty, query.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder",
                                       description: Text("Add a note with the + button."))
            }
        }
        .navigationTitle(title)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(title)")
        .refreshable { await reload() }
        .task(id: query) { await search() }
        .task { await reload() }
        .onAppear(perform: watch)
        .onDisappear { presenter?.stop(); presenter = nil }
        .toolbar { toolbar(settings: settings) }
        .alert(prompt?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField("Name", text: $promptText)
                .accessibilityIdentifier("files.nameField")
            Button("Cancel", role: .cancel) { prompt = nil }
            Button(prompt?.action ?? "OK") { commit(prompt) }
        }
        .confirmationDialog(deleting.map { "Delete “\($0.name)”?" } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let entry = deleting { delete(entry) } }
                .accessibilityIdentifier("files.confirmDelete")
        } message: {
            Text(deleting?.isDirectory == true ? "The folder and everything in it will be deleted." : "This can’t be undone from Catalog.")
        }
        .sheet(item: $moving) { entry in
            MoveSheet(entry: entry, root: root) { destination in move(entry, to: destination) }
                .environment(\.theme, theme)
        }
        .alert("Couldn’t Do That", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ entry: FileEntry, showPath: Bool) -> some View {
        Button { open(entry) } label: {
            FileRow(entry: entry, subtitle: showPath ? parentPath(entry) : nil)
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(theme.hairline)
        .accessibilityIdentifier("file.\(entry.name)")
        .contextMenu { menu(entry) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { deleting = entry } label: { Label("Delete", systemImage: "trash") }
            Button { startRename(entry) } label: { Label("Rename", systemImage: "pencil") }.tint(.gray)
        }
    }

    @ViewBuilder
    private func menu(_ entry: FileEntry) -> some View {
        if entry.cloud == .notDownloaded {
            Button { download(entry) } label: { Label("Download", systemImage: "icloud.and.arrow.down") }
        }
        Button { startRename(entry) } label: { Label("Rename", systemImage: "pencil") }
        Button { moving = entry } label: { Label("Move…", systemImage: "folder") }
        Divider()
        Button(role: .destructive) { deleting = entry } label: { Label("Delete", systemImage: "trash") }
    }

    private func parentPath(_ entry: FileEntry) -> String {
        let parent = scope.relativePath(of: entry.url.deletingLastPathComponent())
        return parent == "." ? root.lastPathComponent : parent
    }

    @ToolbarContentBuilder
    private func toolbar(settings: AppSettings) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker("Sort By", selection: Binding(get: { settings.fileSort }, set: { settings.fileSort = $0 })) {
                    ForEach(FileSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityLabel("Sort")
            Menu {
                Button { startCreate(.note) } label: { Label("New Note", systemImage: "square.and.pencil") }
                    .accessibilityIdentifier("files.newNote")
                Button { startCreate(.folder) } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("files.newFolder")
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("Add")
            .accessibilityIdentifier("files.add")
            if isRoot { SettingsButton() }
        }
    }

    // MARK: Loading

    private func reload() async {
        let folder = folder
        let listed = await Task.detached(priority: .userInitiated) { (try? CoordinatedFiles.list(folder)) ?? [] }.value
        entries = listed
        loaded = true
        // While iCloud downloads something here, check again shortly.
        if listed.contains(where: { $0.cloud == .downloading }) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { await reload() }
        }
    }

    private func search() async {
        guard !query.isEmpty else { results = []; return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let (query, folder) = (query, folder)
        let found = await Task.detached(priority: .userInitiated) { CoordinatedFiles.search(query, in: folder) }.value
        if !Task.isCancelled { results = FileSort.name.sorted(found) }
    }

    private func watch() {
        guard presenter == nil else { return }
        presenter = FilePresenter(url: folder) { Task { await reload() } }
    }

    // MARK: Actions

    private func open(_ entry: FileEntry) {
        let relative = scope.relativePath(of: entry.url)
        path.append(entry.isDirectory ? .folder(relative) : .file(relative))
    }

    private func download(_ entry: FileEntry) {
        try? FileManager.default.startDownloadingUbiquitousItem(at: entry.url)
        Task { await reload() }
    }

    enum NamePrompt: Equatable {
        case note, folder, rename(FileEntry)
        var title: String {
            switch self {
            case .note: "New Note"
            case .folder: "New Folder"
            case .rename: "Rename"
            }
        }
        var action: String { if case .rename = self { "Rename" } else { "Create" } }
    }

    private func startCreate(_ kind: NamePrompt) {
        promptText = kind == .note ? "Untitled" : "New Folder"
        prompt = kind
    }

    private func startRename(_ entry: FileEntry) {
        promptText = entry.name
        prompt = .rename(entry)
    }

    private func commit(_ prompt: NamePrompt?) {
        guard let prompt else { return }
        let name = promptText
        let folder = folder
        self.prompt = nil
        perform {
            switch prompt {
            case .note:
                let url = try CoordinatedFiles.create(named: name, in: folder, directory: false, markdown: true)
                return .open(url, folder: false)
            case .folder:
                try CoordinatedFiles.create(named: name, in: folder, directory: true)
                return .none
            case .rename(let entry):
                _ = try CoordinatedFiles.rename(entry.url, to: name)
                return .none
            }
        }
    }

    private func delete(_ entry: FileEntry) {
        deleting = nil
        perform {
            try CoordinatedFiles.delete(entry.url)
            return .none
        }
    }

    private func move(_ entry: FileEntry, to destination: URL) {
        moving = nil
        perform {
            try CoordinatedFiles.move(entry.url, to: destination.appendingPathComponent(entry.name))
            return .none
        }
    }

    private enum Followup: Sendable { case none, open(URL, folder: Bool) }

    /// Runs a file operation off the main thread, then refreshes and reports.
    private func perform(_ operation: @escaping @Sendable () throws -> Followup) {
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try operation() } }.value
            switch result {
            case .success(.open(let url, let isFolder)):
                await reload()
                let relative = scope.relativePath(of: url)
                path.append(isFolder ? .folder(relative) : .file(relative))
            case .success:
                await reload()
            case .failure(let error):
                failure = error.localizedDescription
                await reload()
            }
        }
    }
}

/// A row: icon, name, date or size, and iCloud state.
struct FileRow: View {
    let entry: FileEntry
    var subtitle: String?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind.symbolName)
                .font(.title3)
                .foregroundStyle(entry.isDirectory ? theme.accent : theme.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(theme.interface(.body))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(theme.interface(.caption))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            switch entry.cloud {
            case .notDownloaded:
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(theme.secondary)
                    .accessibilityLabel("In iCloud")
            case .downloading:
                ProgressView().controlSize(.small)
            case .local:
                if entry.isDirectory { Image(systemName: "chevron.right").font(.footnote).foregroundStyle(theme.dim) }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var detail: String? {
        var parts: [String] = []
        if let subtitle { parts.append(subtitle) }
        if let modified = entry.modified { parts.append(modified.formatted(.relative(presentation: .named))) }
        if !entry.isDirectory, let size = entry.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Picks a destination folder inside the root for a move.
struct MoveSheet: View {
    let entry: FileEntry
    let root: URL
    let onMove: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var folders: [URL] = []

    var body: some View {
        NavigationStack {
            List(folders, id: \.self) { folder in
                let relative = FileScope(root: root).relativePath(of: folder)
                Button {
                    onMove(folder)
                    dismiss()
                } label: {
                    Label(relative == "." ? root.lastPathComponent : relative, systemImage: "folder")
                }
                .disabled(folder == entry.url.deletingLastPathComponent().standardizedFileURL
                          || (folder.path + "/").hasPrefix(entry.url.standardizedFileURL.path + "/"))
            }
            .navigationTitle("Move “\(entry.name)”")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                let root = root
                folders = await Task.detached {
                    var found = [root.standardizedFileURL]
                    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                                                                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
                    while let url = enumerator?.nextObject() as? URL, found.count < 500 {
                        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                        if values?.isDirectory == true, values?.isPackage != true { found.append(url.standardizedFileURL) }
                    }
                    return found
                }.value
            }
        }
    }
}
