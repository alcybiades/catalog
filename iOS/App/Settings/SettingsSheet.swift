import SwiftUI
import CatalogCore

/// Settings: the folder, the Claude API key and model, and the theme.
struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var keyDraft = ""
    @State private var pickingFolder = false
    @State private var showDictation = DictationCenter.demo.settings

    var body: some View {
        @Bindable var settings = model.settings
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Folder", value: model.folder.root?.lastPathComponent ?? "None")
                    Button(model.folder.root == nil ? "Choose Folder…" : "Change Folder…") { pickingFolder = true }
                } header: {
                    Text("Files")
                } footer: {
                    Text("Pick the folder your notes live in, such as one in iCloud Drive. Agents can read and change files only inside it.")
                }

                Section {
                    if model.apiKey.isConfigured {
                        LabeledContent("API Key", value: "Saved in Keychain")
                        Button("Remove Key", role: .destructive) { model.apiKey.delete() }
                    } else {
                        SecureField("sk-ant-…", text: $keyDraft)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("settings.apiKey")
                        Button("Save Key") {
                            model.apiKey.save(keyDraft)
                            keyDraft = ""
                        }
                        .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let error = model.apiKey.lastError { Text(error).foregroundStyle(theme.danger) }
                    Picker("Model", selection: $settings.model) {
                        ForEach(ClaudeModel.all) { option in
                            VStack(alignment: .leading) {
                                Text(option.name)
                                Text(option.detail).font(theme.interface(.caption)).foregroundStyle(.secondary)
                            }
                            .tag(option.id)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("settings.model")
                } header: {
                    Text("Claude")
                } footer: {
                    Text("Agents run on this iPhone and call the Claude API with your key. New chats use the model chosen here.")
                }

                Section {
                    NavigationLink("Dictation") { DictationSettingsView() }
                        .accessibilityIdentifier("settings.dictation")
                }
                .navigationDestination(isPresented: $showDictation) { DictationSettingsView() }

                Section("Appearance") {
                    Picker("Theme", selection: $settings.theme) {
                        ForEach(ThemeChoice.allCases) { choice in
                            ThemeRow(choice: choice).tag(choice)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.theme")
                }
            }
            .font(theme.interface())
            .scrollContentBackground(.hidden)
            .background { ThemedBackground() }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.done")
                }
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    model.folder.adopt(url)
                    model.folderChanged()
                }
            }
        }
    }
}

/// A theme in the picker: a swatch of its background and text, and its name.
/// System and System Glass show both themes they follow, split light/dark.
private struct ThemeRow: View {
    let choice: ThemeChoice

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if choice.followsSystem {
                    HStack(spacing: 0) {
                        ThemeSwatch(kind: choice.pair.light, text: "A")
                        ThemeSwatch(kind: choice.pair.dark, text: "a")
                    }
                } else {
                    ThemeSwatch(kind: choice.resolved(dark: false), text: "Aa")
                }
            }
            .frame(width: 44, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.secondary.opacity(0.3)))
            Text(choice.title)
        }
    }
}

/// One theme's background (over the wallpaper for a glass theme) and text.
private struct ThemeSwatch: View {
    let kind: ThemeKind
    let text: String

    var body: some View {
        let palette = kind.palette
        ZStack {
            if kind.isGlass {
                Wallpaper(dark: palette.isDark)
                Color(palette.background).opacity(palette.backgroundOpacity)
            } else {
                Color(palette.background)
            }
            Text(text).font(.custom(ThemeFonts.body, size: 15)).foregroundStyle(Color(palette.foreground))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}
