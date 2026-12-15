import SwiftUI
import CatalogCore

/// The Files section: the picked folder's tree, and a viewer for each file.
struct FilesSection: View {
    @Binding var path: [FilesRoute]
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var picking = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let root = model.folder.root {
                    FolderView(folder: root, root: root, path: $path)
                } else {
                    emptyState
                }
            }
            .containerBackground(.clear, for: .navigation)
            .navigationDestination(for: FilesRoute.self) { route in
                destination(route)
                    .containerBackground(.clear, for: .navigation)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                model.folder.adopt(url)
                path = []
                model.folderChanged()
            }
        }
    }

    @ViewBuilder
    private func destination(_ route: FilesRoute) -> some View {
        if let root = model.folder.root {
            switch route {
            case .folder(let relative):
                FolderView(folder: root.appendingPathComponent(relative, isDirectory: true), root: root, path: $path)
            case .file(let relative):
                FileViewerHost(file: OpenedFile(url: root.appendingPathComponent(relative), scope: FileScope(root: root)))
            }
        } else {
            ContentUnavailableView("No Folder", systemImage: "folder.badge.questionmark")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Choose a Folder", systemImage: "folder.badge.plus")
                .font(theme.interface(.title2, weight: .semibold))
        } description: {
            Text(model.folder.problem ?? "Pick the folder your notes live in, such as one in iCloud Drive. Catalog and your agents work inside it.")
                .font(theme.interface(.callout))
        } actions: {
            Button("Choose Folder…") { picking = true }
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("files.chooseFolder")
        }
        .navigationTitle("Files")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { SettingsButton() }
        }
    }
}

/// The gear in each section's root toolbar.
struct SettingsButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.showSettings = true } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settings.open")
    }
}
