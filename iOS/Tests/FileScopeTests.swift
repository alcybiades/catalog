import Foundation
import Testing
import CatalogCore

/// The folder boundary agents and the app work inside: every way a path
/// could escape it must be refused.
@Suite struct FileScopeTests {
    let base: URL
    let root: URL
    let scope: FileScope

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("scope-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Notes-evil"), withIntermediateDirectories: true)
        try "secret".write(to: base.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try "hi".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        scope = FileScope(root: root)
    }

    private func refuses(_ path: String, allowRoot: Bool = true) -> Bool {
        (try? scope.resolve(path, allowRoot: allowRoot)) == nil
    }

    @Test func acceptsPathsInside() throws {
        #expect(try scope.resolve("a.md").path == root.appendingPathComponent("a.md").path)
        #expect(try scope.resolve("./a.md").lastPathComponent == "a.md")
        #expect(try scope.resolve("sub/../a.md").lastPathComponent == "a.md")
        #expect(try scope.resolve("sub/new/deeper.md").path.hasSuffix("Notes/sub/new/deeper.md"))
        #expect(try scope.resolve(".").path == root.path)
        #expect(try scope.resolve("").path == root.path)
        #expect(try scope.resolve(root.appendingPathComponent("sub/x.md").path).lastPathComponent == "x.md")
    }

    @Test func refusesParentEscapes() {
        #expect(refuses("../secret.txt"))
        #expect(refuses(".."))
        #expect(refuses("sub/../../secret.txt"))
        #expect(refuses("sub/../../../../../../etc/passwd"))
        #expect(refuses("./../Notes-evil/x"))
    }

    @Test func refusesAbsoluteAndHomePaths() {
        #expect(refuses("/etc/passwd"))
        #expect(refuses(base.appendingPathComponent("secret.txt").path))
        #expect(refuses("~/Documents/x.md"))
        #expect(refuses("file:///etc/passwd"))
        #expect(refuses("https://example.com/x"))
    }

    @Test func refusesSiblingWithSamePrefix() {
        // "/…/Notes-evil" starts with "/…/Notes" but isn't inside it.
        #expect(refuses(base.appendingPathComponent("Notes-evil/x.md").path))
    }

    @Test func refusesSymlinksOut() throws {
        let manager = FileManager.default
        try manager.createSymbolicLink(at: root.appendingPathComponent("out"), withDestinationURL: base)
        try manager.createSymbolicLink(at: root.appendingPathComponent("secret-link.txt"), withDestinationURL: base.appendingPathComponent("secret.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("dangling"), withDestinationURL: base.appendingPathComponent("missing.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("inside"), withDestinationURL: root.appendingPathComponent("sub"))
        #expect(refuses("out/secret.txt"))
        #expect(refuses("out/new-file.md"))
        #expect(refuses("secret-link.txt"))
        #expect(refuses("dangling"))
        #expect(throws: Never.self) { try scope.resolve("inside/x.md") }
    }

    @Test func refusesNulAndRootWhenAsked() {
        #expect(refuses("a.md\0../../x"))
        #expect(refuses(".", allowRoot: false))
        #expect(refuses("sub/..", allowRoot: false))
    }

    @Test func relativePaths() throws {
        #expect(scope.relativePath(of: root) == ".")
        #expect(scope.relativePath(of: root.appendingPathComponent("sub/a.md")) == "sub/a.md")
        #expect(scope.contains(root.appendingPathComponent("a.md")))
        #expect(!scope.contains(base.appendingPathComponent("secret.txt")))
    }
}
