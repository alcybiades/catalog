import Foundation

/// The pure parts of naming sidebar items in place (`SidebarNameEditor`):
/// the untitled names new items start with, Finder-style numbering when one
/// is taken, what a typed name does, and which part of a name is selected
/// when editing starts. Tested by `Support/SidebarNamingTests`.
enum SidebarNaming {
    static let folderName = "untitled folder"
    static let fileName = "untitled"
    static let markdownName = "untitled.md"

    /// `name`, or the first of "name 2", "name 3", … not `taken`, the
    /// number before a file's extension ("untitled 2.md"), as in Finder.
    static func uniqueName(_ name: String, isDirectory: Bool, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        let (base, suffix) = split(name, isDirectory: isDirectory)
        for number in 2..<10_000 {
            let candidate = "\(base) \(number)\(suffix)"
            if !taken(candidate) { return candidate }
        }
        return "\(base) \(UUID().uuidString)\(suffix)"
    }

    /// What a name typed over `current` does.
    enum Outcome: Equatable {
        /// Nothing to do: empty, or the same name.
        case keep
        /// Not a usable name ("." or "..", hidden, too long): the current name stays.
        case invalid
        /// A slash or colon, or a sibling's name: refused, so the person
        /// can fix it (or the current name stays).
        case refused
        case rename(String)
    }

    /// `taken` says whether a sibling already has the name (the item's own
    /// name in another case is not a clash, so "Notes" → "notes" renames).
    static func validate(_ typed: String, current: String, taken: (String) -> Bool) -> Outcome {
        let name = typed.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == current { return .keep }
        if name.contains("/") || name.contains(":") { return .refused }
        if name == "." || name == ".." || name.hasPrefix(".") || name.contains("\0") || name.utf8.count > 255 { return .invalid }
        if name.compare(current, options: .caseInsensitive) == .orderedSame { return .rename(name) }
        return taken(name) ? .refused : .rename(name)
    }

    /// What editing starts with selected: a folder's whole name, a file's
    /// name without its extension ("untitled" of "untitled.md").
    static func editableRange(_ name: String, isDirectory: Bool) -> NSRange {
        NSRange(location: 0, length: split(name, isDirectory: isDirectory).base.utf16.count)
    }

    private static func split(_ name: String, isDirectory: Bool) -> (base: String, suffix: String) {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        guard !isDirectory, !ext.isEmpty, !base.isEmpty else { return (name, "") }
        return (base, "." + ext)
    }
}
