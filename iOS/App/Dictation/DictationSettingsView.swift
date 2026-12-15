import SwiftUI
import CatalogCore

/// Settings → Dictation: how it behaves, the recognizer, the vocabulary
/// and the optional Claude cleanup.
struct DictationSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var newWord = ""

    private var settings: DictationSettings { DictationCenter.shared(for: model).settings }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle("Send When I Stop", isOn: $settings.sendWhenStopped)
                    .accessibilityIdentifier("dictation.settings.sendOnStop")
                Toggle("Open Voice Mode on Tap", isOn: $settings.preferVoiceMode)
            } footer: {
                Text("Tap the mic to start and again to stop, or hold it while you talk and let go to finish. Slide left while holding to cancel. Voice mode shows long dictation full screen.")
            }

            Section {
                Picker("Recognition", selection: $settings.engine) {
                    ForEach(DictationSettings.Engine.allCases) { engine in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.title)
                            Text(engine.detail).font(theme.interface(.caption)).foregroundStyle(.secondary)
                        }
                        .tag(engine)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Recognition")
            } footer: {
                Text("Speech is recognized on this iPhone; audio never leaves it. The first time, iOS downloads the language model.")
            }

            Section {
                Toggle("Agent, File and Folder Names", isOn: $settings.useFolderNames)
                ForEach(settings.words, id: \.self) { word in
                    Text(word)
                }
                .onDelete { settings.words.remove(atOffsets: $0) }
                HStack {
                    TextField("Add a word or name", text: $newWord)
                        .autocorrectionDisabled()
                        .onSubmit(add)
                        .accessibilityIdentifier("dictation.settings.newWord")
                    Button("Add", action: add)
                        .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Vocabulary")
            } footer: {
                Text("Names dictation should spell your way, such as people, projects and products. Near misses (“crea bots”, “Da Vinci resolve”) are corrected to these spellings.")
            }

            Section {
                Toggle("Clean Up with Claude", isOn: $settings.cleanup)
                    .disabled(!model.apiKey.isConfigured)
                    .accessibilityIdentifier("dictation.settings.cleanup")
            } header: {
                Text("Cleanup")
            } footer: {
                if model.apiKey.isConfigured {
                    Text("After you stop, Claude (Haiku 5.5) removes filler words and false starts, fixes punctuation and names, and formats spoken lists, without changing what you said. The transcript is sent to the Claude API. You can revert to the raw text.")
                } else {
                    Text("Add a Claude API key in Settings to clean up dictation: removing filler words and false starts, fixing punctuation and names. Without a key, dictation stays on this iPhone.")
                }
            }
        }
        .font(theme.interface())
        .scrollContentBackground(.hidden)
        .background { ThemedBackground() }
        .navigationTitle("Dictation")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        settings.addWords(newWord)
        newWord = ""
    }
}
