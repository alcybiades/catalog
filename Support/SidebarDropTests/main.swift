import Foundation

// Dropping files on the sidebar (docs/sidebar-drop.md): where a drop lands,
// what is refused, Finder-style names, and the move/copy itself on
// temporary fixtures. Pure logic, no windows.

setbuf(stdout, nil)
var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}

let fm = FileManager.default
let fixture = fm.temporaryDirectory.appendingPathComponent("catalog-sidebar-drop-\(UUID().uuidString)")
try! fm.createDirectory(at: fixture, withIntermediateDirectories: true)
defer {
    // Undo any permission changes so the fixture can be removed.
    if let all = fm.enumerator(atPath: fixture.path) {
        for case let path as String in all { chmod(fixture.appendingPathComponent(path).path, 0o755) }
    }
    try? fm.removeItem(at: fixture)
}
var counter = 0
/// A fresh folder for one scenario.
func scenario() -> URL {
    counter += 1
    let url = fixture.appendingPathComponent("s\(counter)", isDirectory: true)
    try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
@discardableResult func folder(_ base: URL, _ path: String) -> URL {
    let url = base.appendingPathComponent(path, isDirectory: true)
    try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
@discardableResult func file(_ base: URL, _ path: String, _ text: String = "text") -> URL {
    let url = base.appendingPathComponent(path)
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! text.write(to: url, atomically: true, encoding: .utf8)
    return url
}
func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
func names(_ steps: [SidebarDrop.Step]) -> [String] { steps.map(\.target.lastPathComponent) }
func refusal(_ result: Result<[URL], SidebarDrop.Refusal>) -> SidebarDrop.Refusal? {
    if case .failure(let refusal) = result { return refusal }
    return nil
}
func accepted(_ result: Result<[URL], SidebarDrop.Refusal>) -> [String]? {
    if case .success(let urls) = result { return urls.map(\.lastPathComponent) }
    return nil
}
let forcedCopy: (URL, URL) -> Bool = { _, _ in false }

// MARK: - Target

do {
    let root = URL(fileURLWithPath: "/w")
    check("a folder row is the destination",
          SidebarDrop.destination(proposedItem: URL(fileURLWithPath: "/w/A"), itemIsDirectory: true, root: root)?.path == "/w/A")
    check("a file row retargets to its folder",
          SidebarDrop.destination(proposedItem: URL(fileURLWithPath: "/w/A/n.md"), itemIsDirectory: false, root: root)?.path == "/w/A")
    check("empty space lands in the shown root", SidebarDrop.destination(proposedItem: nil, itemIsDirectory: false, root: root) == root)
    check("no root, no destination", SidebarDrop.destination(proposedItem: nil, itemIsDirectory: false, root: nil) == nil)
}

// MARK: - Operation

do {
    check("move by default", SidebarDrop.operation(allowsMove: true, allowsCopy: true, allowsGeneric: true, optionHeld: false) == .move)
    check("Option copies", SidebarDrop.operation(allowsMove: true, allowsCopy: true, allowsGeneric: true, optionHeld: true) == .copy)
    check("Option's mask (copy only) copies", SidebarDrop.operation(allowsMove: false, allowsCopy: true, allowsGeneric: false, optionHeld: true) == .copy)
    check("a source that doesn't allow move copies",
          SidebarDrop.operation(allowsMove: false, allowsCopy: true, allowsGeneric: false, optionHeld: false) == .copy)
    check("generic counts as move", SidebarDrop.operation(allowsMove: false, allowsCopy: false, allowsGeneric: true, optionHeld: false) == .move)
    check("nothing allowed refuses", SidebarDrop.operation(allowsMove: false, allowsCopy: false, allowsGeneric: false, optionHeld: false) == nil)
    check("undo names", SidebarDropOperation.move.actionName == "Move" && SidebarDropOperation.copy.actionName == "Copy")
}

// MARK: - Validity

do {
    let base = scenario()
    let a = folder(base, "A"), inner = folder(base, "A/Inner"), b = folder(base, "B")
    let note = file(base, "A/note.md"), loose = file(base, "loose.md")
    check("a folder into itself is refused", refusal(SidebarDrop.validate(sources: [a], destination: a)) == .intoItself("A"))
    check("a folder into its descendant is refused", refusal(SidebarDrop.validate(sources: [a], destination: inner)) == .intoItself("A"))
    check("one bad item refuses the whole drop", refusal(SidebarDrop.validate(sources: [loose, a], destination: inner)) == .intoItself("A"))
    check("onto the folder it's in is refused", refusal(SidebarDrop.validate(sources: [note], destination: a)) == .alreadyThere)
    check("a folder onto its own parent is refused", refusal(SidebarDrop.validate(sources: [a], destination: base)) == .alreadyThere)
    check("items already there are skipped, the rest move",
          accepted(SidebarDrop.validate(sources: [note, loose], destination: a)) == ["loose.md"])
    check("a sibling whose name extends the folder's is fine",
          accepted(SidebarDrop.validate(sources: [folder(base, "A 2")], destination: a)) == ["A 2"])
    check("an item inside a dropped folder travels with it",
          accepted(SidebarDrop.validate(sources: [a, note, inner], destination: b)) == ["A"])
    check("duplicates count once", accepted(SidebarDrop.validate(sources: [loose, loose], destination: b)) == ["loose.md"])
    check("an unwritable destination is refused",
          refusal(SidebarDrop.validate(sources: [loose], destination: b, isWritable: { _ in false })) == .notWritable)
    let locked = folder(base, "Locked")
    chmod(locked.path, 0o555)
    check("a read-only folder is refused", refusal(SidebarDrop.validate(sources: [loose], destination: locked)) == .notWritable)
    chmod(locked.path, 0o755)
    check("nothing dropped is refused", refusal(SidebarDrop.validate(sources: [], destination: b)) == .nothingToDrop)
    // /var/folders/… and /private/var/folders/… are one place.
    let resolved = URL(fileURLWithPath: SidebarDrop.canonicalPath(a))
    check("symlinked spellings of one folder compare equal",
          refusal(SidebarDrop.validate(sources: [resolved], destination: a.appendingPathComponent("Inner"))) == .intoItself("A")
          && refusal(SidebarDrop.validate(sources: [note], destination: resolved)) == .alreadyThere)
}

// MARK: - Naming

do {
    func unique(_ name: String, directory: Bool = false, _ taken: [String]) -> String {
        let set = Set(taken.map { $0.lowercased() })
        return SidebarDrop.uniqueName(name, isDirectory: directory) { set.contains($0.lowercased()) }
    }
    check("a free name is kept", unique("Name.md", ["Other.md"]) == "Name.md")
    check("a clash numbers from 2", unique("Name.md", ["Name.md"]) == "Name 2.md")
    check("numbering skips taken numbers", unique("Name.md", ["Name.md", "Name 2.md"]) == "Name 3.md")
    check("a numbered name gets its own number", unique("Name 2.md", ["Name 2.md"]) == "Name 2 2.md")
    check("folders number the whole name", unique("Name", directory: true, ["Name"]) == "Name 2")
    check("a folder with a dot is not split", unique("v1.2", directory: true, ["v1.2"]) == "v1.2 2")
    check("a file without an extension", unique("README", ["README"]) == "README 2")
    check("a dot file keeps its name whole", unique(".env", [".env"]) == ".env 2")
    check("clashes ignore case", unique("name.MD", ["Name.md"]) == "name 2.MD")
    check("a year is not a counter", unique("Report 2024.md", ["Report 2024.md"]) == "Report 2024 2.md")
}

// MARK: - Plan

do {
    let base = scenario()
    let dest = folder(base, "Dest")
    file(base, "Dest/a.md"); file(base, "Dest/.hidden")
    let a1 = file(base, "X/a.md"), a2 = file(base, "Y/a.md"), hidden = file(base, "X/.hidden"), dir = folder(base, "X/Sub")
    let steps = SidebarDrop.plan(sources: [a1, a2, hidden, dir], destination: dest)
    check("plan keeps both on clashes", names(steps) == ["a 2.md", "a 3.md", ".hidden 2", "Sub"])
    check("plan knows folders", steps.map(\.isDirectory) == [false, false, false, true])
    check("plan targets the destination", steps.allSatisfy { $0.target.deletingLastPathComponent().standardizedFileURL == dest.standardizedFileURL })
}

// MARK: - Transfer

do {
    let base = scenario()
    let dest = folder(base, "Dest")
    let note = file(base, "Src/note.md", "note")
    let tree = folder(base, "Src/Tree"); file(tree, "deep/leaf.md", "leaf")
    file(base, "Dest/note.md", "existing")
    let steps = SidebarDrop.plan(sources: [note, tree], destination: dest)
    let outcome = SidebarTransfer.perform(steps, operation: .move)
    check("move: all steps done", outcome.done.count == 2 && outcome.failures.isEmpty)
    check("move: the clash kept both", read(dest.appendingPathComponent("note.md")) == "existing"
          && read(dest.appendingPathComponent("note 2.md")) == "note")
    check("move: the folder moved with its contents", read(dest.appendingPathComponent("Tree/deep/leaf.md")) == "leaf")
    check("move: the sources are gone", !exists(note) && !exists(tree))
    check("same-volume moves are renames", SidebarTransfer.isRenameOnly(steps, operation: .move)
          && !SidebarTransfer.isRenameOnly(steps, operation: .copy)
          && !SidebarTransfer.isRenameOnly(steps, operation: .move, sameVolume: forcedCopy))

    // Undo: back where they were.
    let back = SidebarTransfer.perform(SidebarTransfer.reversed(outcome.done), operation: .move)
    check("undo move: restored", back.failures.isEmpty && read(note) == "note" && read(tree.appendingPathComponent("deep/leaf.md")) == "leaf"
          && !exists(dest.appendingPathComponent("note 2.md")) && read(dest.appendingPathComponent("note.md")) == "existing")
    // Redo, then something takes the original's place: undo refuses that item only.
    let again = SidebarTransfer.perform(outcome.done, operation: .move)
    file(base, "Src/note.md", "newcomer")
    let blocked = SidebarTransfer.perform(SidebarTransfer.reversed(again.done), operation: .move)
    check("undo never overwrites", blocked.failures.map(\.name) == ["note 2.md"] && blocked.done.count == 1
          && read(note) == "newcomer" && read(dest.appendingPathComponent("note 2.md")) == "note")
}

do {
    // Across volumes: copy, then remove the source only once the copy is whole.
    let base = scenario()
    let dest = folder(base, "Dest")
    let tree = folder(base, "Src/Tree"); file(tree, "one.md", "1"); file(tree, "sub/two.md", "2")
    let lone = file(base, "Src/lone.md", "lone")
    let outcome = SidebarTransfer.perform(SidebarDrop.plan(sources: [tree, lone], destination: dest), operation: .move, sameVolume: forcedCopy)
    check("cross-volume move: copied then removed", outcome.failures.isEmpty && !exists(tree) && !exists(lone)
          && read(dest.appendingPathComponent("Tree/sub/two.md")) == "2" && read(dest.appendingPathComponent("lone.md")) == "lone")

    // A copy that fails partway keeps the source and leaves no partial copy.
    let broken = folder(base, "Src/Broken"); file(broken, "ok.md", "ok")
    let secret = file(broken, "secret.md", "secret")
    chmod(secret.path, 0o000)
    let failed = SidebarTransfer.perform(SidebarDrop.plan(sources: [broken], destination: dest), operation: .move, sameVolume: forcedCopy)
    chmod(secret.path, 0o644)
    check("cross-volume move: a failed copy keeps the source", failed.done.isEmpty && failed.failures.map(\.name) == ["Broken"]
          && read(secret) == "secret" && read(broken.appendingPathComponent("ok.md")) == "ok")
    check("cross-volume move: no partial copy is left", !exists(dest.appendingPathComponent("Broken")))
    check("failures say why", failed.failures.first.map { !$0.reason.isEmpty } ?? false)
}

do {
    // Copy (Option) keeps the source; partial success keeps what worked.
    let base = scenario()
    let dest = folder(base, "Dest")
    let note = file(base, "Src/note.md", "note")
    let gone = base.appendingPathComponent("Src/gone.md")
    let steps = SidebarDrop.plan(sources: [note, gone], destination: dest)
    let outcome = SidebarTransfer.perform(steps, operation: .copy)
    check("copy keeps the source", read(note) == "note" && read(dest.appendingPathComponent("note.md")) == "note")
    check("partial success keeps what worked", outcome.done.count == 1 && outcome.failures.map(\.name) == ["gone.md"])
    // Something appears at the target after planning: never overwritten.
    let late = SidebarDrop.plan(sources: [note], destination: dest)
    file(base, "Dest/\(late[0].target.lastPathComponent)", "late")
    let clash = SidebarTransfer.perform(late, operation: .move)
    check("a target that appeared later is not overwritten", clash.done.isEmpty && read(late[0].target) == "late" && read(note) == "note")

    // Undo copy: the copies go to the Trash; here a fixture folder stands
    // in for it (the tests never touch the user's Trash).
    let trash = base.appendingPathComponent("Trash")
    file(base, "Trash/note.md", "earlier")
    let undone = SidebarTransfer.trashCopies(outcome.done, trash: trash)
    check("undo copy trashes the copies, not the originals", undone.done.count == 1 && !exists(dest.appendingPathComponent("note.md"))
          && read(trash.appendingPathComponent("note 2.md")) == "note" && read(trash.appendingPathComponent("note.md")) == "earlier"
          && read(note) == "note")
}

// MARK: - Tabs follow

do {
    let base = scenario()
    let from = base.appendingPathComponent("Notes"), to = base.appendingPathComponent("Dest/Notes")
    let moves = [(from: from, to: to), (from: base.appendingPathComponent("a.md"), to: base.appendingPathComponent("Dest/a 2.md"))]
    check("a moved file's tab follows", SidebarDrop.relocated(base.appendingPathComponent("a.md"), by: moves)?.lastPathComponent == "a 2.md")
    check("a file inside a moved folder follows",
          SidebarDrop.relocated(from.appendingPathComponent("x/y.md"), by: moves)?.standardizedFileURL.path == to.appendingPathComponent("x/y.md").path)
    check("a similarly named sibling doesn't", SidebarDrop.relocated(base.appendingPathComponent("Notes 2/y.md"), by: moves) == nil)
    check("an unrelated file doesn't", SidebarDrop.relocated(base.appendingPathComponent("b.md"), by: moves) == nil)
    let resolved = URL(fileURLWithPath: SidebarDrop.canonicalPath(base)).appendingPathComponent("a.md")
    check("a tab spelled through a symlink follows", SidebarDrop.relocated(resolved, by: moves) != nil)
}

print(failures == 0 ? "All sidebar drop tests passed" : "\(failures) sidebar drop test(s) failed")
exit(failures == 0 ? 0 : 1)
