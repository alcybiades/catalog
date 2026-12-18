import Foundation
import Testing
import UIKit
import CatalogCore
@testable import CatalogiOS

@MainActor @Suite struct AppTests {
    @Test func viewerRegistryPicksByKind() {
        let scope = FileScope(root: URL(fileURLWithPath: "/tmp/Notes"))
        func viewer(_ name: String) -> String {
            FileViewerRegistry.viewer(for: OpenedFile(url: scope.root.appendingPathComponent(name), scope: scope)).identifier
        }
        #expect(viewer("a.md") == "markdown")
        #expect(viewer("a.json") == "markdown")
        #expect(viewer("a.png") == "image")
        #expect(viewer("a.pdf") == "pdf")
        #expect(viewer("a.mov") == "video")
        #expect(viewer("a.mp4") == "video")
        #expect(viewer("a.m4a") == "audio")
        #expect(viewer("a.mp3") == "audio")
        #expect(viewer("a.obj") == "model")
        #expect(viewer("a.usdz") == "model")
        #expect(viewer("a.glb") == "model")
        #expect(viewer("a.csv") == "spreadsheet")
        #expect(viewer("a.tsv") == "spreadsheet")
        #expect(viewer("a.xlsx") == "spreadsheet")
        #expect(viewer("a.numbers") == "document")
        #expect(viewer("a.xls") == "document")
        #expect(viewer("a.docx") == "document")
        #expect(viewer("a.pages") == "document")
        #expect(viewer("a.key") == "document")
        #expect(viewer("a.pptx") == "document")
        #expect(viewer("a.zip") == "quicklook")
    }

    @Test func macFontsAreOnIOS() {
        #expect(AppTheme.isAvailable(ThemeFonts.body))
        #expect(AppTheme.isAvailable(ThemeFonts.interface))
    }

    @Test func themeChoiceStorage() {
        #expect(ThemeChoice(stored: "darkGlass") == .fixed(.darkGlass))
        #expect(ThemeChoice(stored: "dark-glass") == .fixed(.darkGlass))
        // A fresh install, and earlier builds' "automatic", are System Glass.
        #expect(ThemeChoice(stored: nil) == .systemGlass)
        #expect(ThemeChoice(stored: "automatic") == .systemGlass)
        #expect(ThemeChoice(stored: "nonsense") == .systemGlass)
        #expect(ThemeChoice(stored: "system") == .system)
        #expect(ThemeChoice(stored: "system-glass") == .systemGlass)
        #expect(ThemeChoice.systemGlass.resolved(for: .dark) == .darkGlass)
        #expect(ThemeChoice.systemGlass.resolved(for: .light) == .lightGlass)
        #expect(ThemeChoice.system.resolved(for: .dark) == .dark)
        #expect(ThemeChoice.system.resolved(for: .light) == .light)
        #expect(ThemeChoice.fixed(.paper).resolved(for: .dark) == .paper)
        #expect(ThemeChoice.allCases.prefix(2).map(\.title) == ["System", "System Glass"])
        #expect(ThemeChoice.system.followsSystem && !ThemeChoice.fixed(.light).followsSystem)
        // The followers keep their own stored value.
        let defaults = UserDefaults(suiteName: "theme-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        settings.theme = .system
        #expect(defaults.string(forKey: "theme") == "system")
        #expect(AppSettings(defaults: defaults).theme == .system)
    }

    @Test func chatRunsAToolAndSaves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = ChatArchive(directory: root.appendingPathComponent(".chats"))
        let store = ChatStore(archive: archive)
        let session = store.newChat(agents: [], workspace: nil, model: ClaudeModel.sonnet.id)
        let transport = ScriptedTransport(steps: [.tool("write_file", #"{"path": "hello.md", "content": "hi"}"#), .text("Wrote it.")],
                                          wordDelay: .zero)
        session.send("Write hello", context: ChatTurnContext(transport: transport, scope: FileScope(root: root), roster: [], permissions: nil))
        #expect(session.isResponding)
        while session.isResponding { try await Task.sleep(for: .milliseconds(20)) }

        #expect(session.items.map(\.kind) == [.user, .tool, .assistant])
        #expect(session.items[1].text == "Created hello.md")
        #expect(session.items[1].path == "hello.md")
        #expect(session.items[2].text == "Wrote it.")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("hello.md").path))

        archive.waitForWrites()
        let saved = archive.loadAll()
        #expect(saved.count == 1)
        #expect(saved[0].model == ClaudeModel.sonnet.id)
        #expect(saved[0].threads[ChatRecord.genericThread]?.history?.count == 2)
        let restored = ChatSession(record: saved[0])
        #expect(restored.items.map(\.text) == session.items.map(\.text))
        #expect(restored.items[1].path == "hello.md")
    }

    /// The real keychain path (the simulator's keychain for this test host).
    @Test func keychainStoresTheKey() {
        let store = APIKeyStore(inMemory: false)
        let previous = APIKeyStore.read()
        store.save("  placeholder-key-for-tests  ")
        #expect(store.lastError == nil)
        #expect(store.isConfigured)
        #expect(APIKeyStore.read() == "placeholder-key-for-tests")
        #expect(store.provider() == "placeholder-key-for-tests")
        store.delete()
        #expect(APIKeyStore.read() == nil)
        #expect(!store.isConfigured)
        if let previous { store.save(previous) }
    }

    @Test func composerInputInserts() {
        let input = ComposerInput()
        input.insert("Hello")
        input.insert("world")
        #expect(input.draft == "Hello world")
        input.replaceDraft(with: "x")
        #expect(input.draft == "x")
    }
}
