import Foundation

// Naming sidebar items in place (Sources/Catalog/SidebarNaming.swift):
// untitled names, Finder-style numbering, what a typed name does, and what
// editing starts with selected. Run by `make test`.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { print("FAIL \(name)"); failures += 1 }
}
func expect<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    check(name + (actual == expected ? "" : " (got \(actual), want \(expected))"), actual == expected)
}

// MARK: Untitled names
func unique(_ name: String, folder: Bool = false, taken: Set<String>) -> String {
    SidebarNaming.uniqueName(name, isDirectory: folder) { taken.contains($0) }
}
expect("defaults: folder", SidebarNaming.folderName, "untitled folder")
expect("defaults: markdown", SidebarNaming.markdownName, "untitled.md")
expect("defaults: plain file", SidebarNaming.fileName, "untitled")
expect("unique: free name is kept", unique("untitled folder", folder: true, taken: ["Notes"]), "untitled folder")
expect("unique: a clash numbers from 2", unique("untitled folder", folder: true, taken: ["untitled folder"]), "untitled folder 2")
expect("unique: skips numbers in use", unique("untitled folder", folder: true, taken: ["untitled folder", "untitled folder 2", "untitled folder 3"]), "untitled folder 4")
expect("unique: the number goes before a file's extension", unique("untitled.md", taken: ["untitled.md"]), "untitled 2.md")
expect("unique: a plain file", unique("untitled", taken: ["untitled", "untitled 2"]), "untitled 3")
expect("unique: a folder's dot is part of its name", unique("v1.0", folder: true, taken: ["v1.0"]), "v1.0 2")
expect("unique: a file only with another extension doesn't clash", unique("untitled.md", taken: ["untitled.txt", "untitled"]), "untitled.md")

// MARK: Validating a typed name
func outcome(_ typed: String, current: String = "untitled folder", taken: Set<String> = ["Notes", "Archive.md", "untitled folder"]) -> SidebarNaming.Outcome {
    SidebarNaming.validate(typed, current: current) { taken.contains($0) }
}
expect("validate: a new name renames", outcome("Drafts"), .rename("Drafts"))
expect("validate: surrounding spaces are trimmed", outcome("  Drafts \n"), .rename("Drafts"))
expect("validate: empty keeps the name", outcome(""), .keep)
expect("validate: only spaces keep the name", outcome("   "), .keep)
expect("validate: unchanged keeps the name", outcome("untitled folder"), .keep)
expect("validate: a sibling's name is refused", outcome("Notes"), .refused)
expect("validate: a sibling file's name is refused", outcome("Archive.md"), .refused)
expect("validate: a slash is refused", outcome("a/b"), .refused)
expect("validate: a colon is refused", outcome("a:b"), .refused)
expect("validate: dot is invalid", outcome("."), .invalid)
expect("validate: dot-dot is invalid", outcome(".."), .invalid)
expect("validate: a hidden name is invalid", outcome(".secret"), .invalid)
expect("validate: over 255 bytes is invalid", outcome(String(repeating: "é", count: 128)), .invalid)
expect("validate: 255 bytes is fine", outcome(String(repeating: "a", count: 255)), .rename(String(repeating: "a", count: 255)))
expect("validate: a case-only change renames (its own name isn't a clash)", outcome("Notes", current: "notes", taken: ["notes", "Notes"]), .rename("Notes"))
expect("validate: a file's new extension", outcome("Plan.txt", current: "untitled.md", taken: ["untitled.md"]), .rename("Plan.txt"))

// MARK: What editing starts with selected
func selected(_ name: String, folder: Bool = false) -> String {
    (name as NSString).substring(with: SidebarNaming.editableRange(name, isDirectory: folder))
}
expect("selection: a folder's whole name", selected("untitled folder", folder: true), "untitled folder")
expect("selection: a folder with a dot, whole", selected("v1.0", folder: true), "v1.0")
expect("selection: a file's base name", selected("untitled.md"), "untitled")
expect("selection: a file without extension, whole", selected("untitled"), "untitled")
expect("selection: only the last extension goes", selected("archive.tar.gz"), "archive.tar")
expect("selection: a dotfile is all name", selected(".gitignore"), ".gitignore")
expect("selection: counts UTF-16 (emoji)", SidebarNaming.editableRange("🎬 cut.md", isDirectory: false), NSRange(location: 0, length: 6))

print(failures == 0 ? "sidebar naming: all passed" : "sidebar naming: \(failures) failed")
exit(failures == 0 ? 0 : 1)
