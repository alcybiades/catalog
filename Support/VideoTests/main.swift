import AppKit

precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING before running video tests")
setbuf(stdout, nil)
_ = NSApplication.shared

// Fixtures are generated fresh into a temporary folder; nothing is committed.
let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-video-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)

runReducerTests()
runCommandJSONTests()
runTimelineTests()
runProjectFileTests(in: fixtureDirectory)
runInterchangeTests()

let fixtures = try await FixtureMedia.generate(in: fixtureDirectory.appendingPathComponent("Media", isDirectory: true))
let library = MediaLibrary(cacheDirectory: fixtureDirectory.appendingPathComponent("Cache", isDirectory: true))
await runMediaTests(fixtures, library: library)
await runCompositionTests(fixtures, library: library)
await runAudioMixTests(fixtures, library: library)
await runExportTests(fixtures, library: library, directory: fixtureDirectory)
await runHandoffTests(fixtures, directory: fixtureDirectory)
await runCacheTests(fixtures, directory: fixtureDirectory)
await runSessionTests(fixtures, library: library, directory: fixtureDirectory)
await runEditorWindowTests(fixtures, library: library, directory: fixtureDirectory)
await runIntegrationTests(fixtures, library: library)
await runAgentToolTests(fixtures, library: library, directory: fixtureDirectory)

try? FileManager.default.removeItem(at: fixtureDirectory)
try? FileManager.default.removeItem(at: AppState.supportDirectory)
if Harness.failures > 0 {
    print("\(Harness.failures) video test(s) failed")
    exit(1)
}
print("All video tests passed")
