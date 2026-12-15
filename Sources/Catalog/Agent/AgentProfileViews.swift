import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Avatars

/// An agent's picture in a circle: its avatar file, else a monogram on a
/// color derived from its name. With no profile, an empty circle with a +
/// (the "add an agent" state).
struct AgentAvatarView: View {
    let profile: AgentProfile?
    let size: CGFloat

    @State private var image: CGImage?

    /// Changes when the file is replaced, so a new picture loads.
    private var key: String {
        guard let url = profile?.avatarURL else { return "" }
        return "\(url.path)|\(profile?.avatarModified?.timeIntervalSinceReferenceDate ?? 0)|\(Int(size))"
    }

    var body: some View {
        ZStack {
            if let profile {
                if let image, profile.avatarURL != nil {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                } else {
                    AgentMonogram(name: profile.name, size: size)
                }
            } else {
                Circle()
                    .strokeBorder(WikiTheme.secondary.opacity(0.7), lineWidth: max(1, size / 22))
                Image(systemName: "plus")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            if profile != nil { Circle().strokeBorder(WikiTheme.wash.opacity(0.1), lineWidth: 0.5) }
        }
        .contentShape(Circle())
        .accessibilityLabel(profile?.name ?? "Add an agent")
        .task(id: key) {
            guard let url = profile?.avatarURL else { image = nil; return }
            image = await AgentAvatarCache.image(url: url, key: key, pixels: Int(size * 2))
        }
    }
}

/// Decoded avatars, keyed by path, modification date and size.
enum AgentAvatarCache {
    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    nonisolated(unsafe) private static let cache = NSCache<NSString, Box>()

    static func image(url: URL, key: String, pixels: Int) async -> CGImage? {
        if let box = cache.object(forKey: key as NSString) { return box.image }
        let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: max(pixels, 32)]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if let decoded { cache.setObject(Box(decoded), forKey: key as NSString) }
        return decoded
    }
}

/// Initials on a color picked from the name, the same on every launch.
struct AgentMonogram: View {
    let name: String
    let size: CGFloat

    static let palette: [UInt32] = [0x5B7FD6, 0x3E9C8F, 0xC7653E, 0x8D62C9, 0xC24E6E, 0x4F8F4A,
                                    0xB0832B, 0x2F86B3, 0x9B5A3C, 0x6A6FC2, 0x3C8C6E, 0xA4508F]

    /// A stable FNV-1a hash (Swift's own hashing is seeded per launch).
    static func colorHex(for name: String) -> UInt32 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.lowercased().utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return palette[Int(hash % UInt64(palette.count))]
    }

    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.joined()
    }

    var body: some View {
        let hex = Self.colorHex(for: name)
        ZStack {
            Circle().fill(LinearGradient(colors: [Color(hex: hex).mix(with: .white, by: 0.12), Color(hex: hex)],
                                         startPoint: .top, endPoint: .bottom))
            Text(Self.initials(of: name))
                .font(.system(size: size * (Self.initials(of: name).count > 1 ? 0.38 : 0.44), weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
        }
        .frame(width: size, height: size)
    }
}

/// Overlapping avatars for a group chat: up to three, then "+N".
struct AgentAvatarStack: View {
    let profiles: [AgentProfile]
    let size: CGFloat
    /// The ring that separates overlapping avatars; match what's behind them.
    var ring: Color = WikiTheme.background

    private var shown: [AgentProfile] { Array(profiles.prefix(profiles.count > 3 ? 2 : 3)) }
    private var extra: Int { profiles.count - shown.count }

    var body: some View {
        HStack(spacing: -size * 0.36) {
            if profiles.isEmpty {
                AgentAvatarView(profile: nil, size: size)
            }
            ForEach(shown) { profile in
                AgentAvatarView(profile: profile, size: size)
                    .padding(1.5)
                    .background(ring, in: Circle())
            }
            if extra > 0 {
                Text("+\(extra)")
                    .font(.system(size: size * 0.36, weight: .semibold, design: .rounded))
                    .foregroundStyle(WikiTheme.foreground)
                    .frame(width: size, height: size)
                    .background(WikiTheme.wash.opacity(0.14), in: Circle())
                    .background(WikiTheme.background, in: Circle())
                    .padding(1.5)
                    .background(ring, in: Circle())
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profiles.map(\.name).joined(separator: ", "))
    }
}

/// Scripting (`--agent-sheet avatars`): the empty "add" circle, then
/// stacks of one agent up to all of them.
struct AgentAvatarGallery: View {
    let roster: AgentRoster

    var body: some View {
        HStack(spacing: 18) {
            AgentAvatarView(profile: nil, size: 30)
            ForEach(1...max(1, roster.agents.count), id: \.self) { count in
                AgentAvatarStack(profiles: Array(roster.agents.prefix(count)), size: 30)
            }
        }
        .padding(24)
        .background(WikiTheme.background.ignoresSafeArea())
    }
}

// MARK: - Presenting

/// Shows the agent views from AppKit: as a sheet on a window, or in a
/// popover. The views themselves only need closures and bindings.
@MainActor
enum AgentSheets {
    /// Presents `content` as a sheet on `window`. The builder gets the
    /// action that ends the sheet.
    @discardableResult
    static func present<Content: View>(on window: NSWindow, @ViewBuilder _ content: (@escaping () -> Void) -> Content) -> NSWindow {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.titled, .fullSizeContentView],
                             backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let dismiss: () -> Void = { [weak window, weak sheet] in
            guard let sheet else { return }
            if let parent = window ?? sheet.sheetParent { parent.endSheet(sheet) } else { sheet.orderOut(nil) }
        }
        let host = NSHostingController(rootView: content(dismiss).preferredColorScheme(WikiTheme.colorScheme))
        host.sizingOptions = [.preferredContentSize]
        sheet.contentViewController = host
        sheet.appearance = NSAppearance(named: WikiTheme.colorScheme == .dark ? .darkAqua : .aqua)
        sheet.backgroundColor = NSColor(WikiTheme.background)
        window.beginSheet(sheet)
        return sheet
    }

    /// Shows `content` in a transient popover pointing at `rect` in `view`.
    @discardableResult
    static func popover<Content: View>(_ content: Content, relativeTo rect: NSRect, of view: NSView,
                                       edge: NSRectEdge = .maxY) -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !AppState.isTesting
        popover.hasFullSizeContent = true
        let host = NSHostingController(rootView: content.preferredColorScheme(WikiTheme.colorScheme))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.appearance = NSAppearance(named: WikiTheme.colorScheme == .dark ? .darkAqua : .aqua)
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
        return popover
    }
}

/// Chooses a picture with the open panel, or reads one dropped in.
@MainActor
enum AgentImageInput {
    static func choose(_ completion: @escaping (NSImage) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture for the agent"
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url, let image = NSImage(contentsOf: url), image.isValid else { return }
            completion(image)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    static let dropTypes: [UTType] = [.fileURL, .image]

    /// Loads the first image among dropped items; true if one may come.
    static func drop(_ providers: [NSItemProvider], _ completion: @escaping (NSImage) -> Void) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, let image = NSImage(contentsOf: url), image.isValid else { return }
                    DispatchQueue.main.async { completion(image) }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let image = NSImage(data: data), image.isValid else { return }
                    DispatchQueue.main.async { completion(image) }
                }
                return true
            }
        }
        return false
    }
}

/// A large round picture that opens the image chooser on click and takes
/// dropped images, with a camera badge.
private struct PictureWell<Placeholder: View>: View {
    let image: NSImage?
    let size: CGFloat
    let choose: (NSImage) -> Void
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var hovering = false
    @State private var targeted = false

    var body: some View {
        Button { AgentImageInput.choose(choose) } label: {
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    placeholder()
                }
                if hovering || targeted {
                    Circle().fill(.black.opacity(0.35))
                    Text(targeted ? "Drop" : "Choose…")
                        .font(WikiTheme.interface(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: size, height: size)
            .overlay {
                Circle().strokeBorder(targeted ? Color.accentColor : WikiTheme.wash.opacity(0.12), lineWidth: targeted ? 2.5 : 0.5)
            }
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "camera.fill")
                    .font(.system(size: size * 0.12, weight: .semibold))
                    .foregroundStyle(WikiTheme.foreground)
                    .frame(width: size * 0.3, height: size * 0.3)
                    .background(WikiTheme.background, in: Circle())
                    .overlay { Circle().strokeBorder(WikiTheme.wash.opacity(0.15), lineWidth: 0.5) }
                    .offset(x: -size * 0.01, y: -size * 0.01)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .onDrop(of: AgentImageInput.dropTypes, isTargeted: $targeted) { AgentImageInput.drop($0, choose) }
        .help("Click to choose a picture, or drop one here")
        .accessibilityLabel("Picture")
    }
}

/// A label above a field, in the panel's small caps style.
private struct FieldLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(WikiTheme.interface(size: 11, weight: .semibold))
            .foregroundStyle(WikiTheme.secondary)
    }
}

/// A multi-line field with a placeholder, drawn like the app's other editors.
private struct NotesEditor: View {
    @Binding var text: String
    let placeholder: String
    let height: CGFloat

    var body: some View {
        TextEditor(text: $text)
            .font(WikiTheme.interface(size: 13))
            .foregroundStyle(WikiTheme.foreground)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .background(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(WikiTheme.interface(size: 13))
                        .foregroundStyle(WikiTheme.dim)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: height)
            .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WikiTheme.wash.opacity(0.1), lineWidth: 0.5) }
    }
}

// MARK: - New Agent

/// The New Agent sheet: a picture, a unique name, and a description that
/// becomes the agent's instructions. `completion` gets the new profile, or
/// nil when cancelled.
struct NewAgentSheet: View {
    let roster: AgentRoster
    let completion: (AgentProfile?) -> Void

    @State private var name = ""
    @State private var instructions = ""
    @State private var picture: NSImage?
    @State private var nameEdited = false
    @State private var error: String?

    init(roster: AgentRoster, completion: @escaping (AgentProfile?) -> Void) {
        self.roster = roster
        self.completion = completion
    }

    static let descriptionPlaceholder = """
    What is this agent’s role? What should it know, and how should it behave?

    For example: You’re the archivist for this novel. Keep track of characters, places and dates, and point out continuity errors. Be brief and cite the chapter.
    """

    private var problem: String? { roster.nameProblem(name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("New Agent")
                .font(WikiTheme.interface(size: 15, weight: .semibold))
                .foregroundStyle(WikiTheme.heading)
            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 6) {
                    PictureWell(image: picture, size: 84, choose: { picture = $0 }) {
                        if name.trimmingCharacters(in: .whitespaces).isEmpty {
                            ZStack {
                                Circle().fill(WikiTheme.wash.opacity(0.08))
                                Image(systemName: "person.fill")
                                    .font(.system(size: 34))
                                    .foregroundStyle(WikiTheme.dim)
                            }
                        } else {
                            AgentMonogram(name: name, size: 84)
                        }
                    }
                    if picture != nil {
                        Button("Remove") { picture = nil }
                            .buttonStyle(.plain)
                            .font(WikiTheme.interface(size: 11))
                            .foregroundStyle(WikiTheme.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Name")
                    TextField("Name", text: $name, prompt: Text("e.g. Lorekeeper"))
                        .textFieldStyle(.roundedBorder)
                        .font(WikiTheme.interface(size: 13))
                        .onChange(of: name) { nameEdited = true; error = nil }
                        .onSubmit(create)
                    Text(nameMessage)
                        .font(WikiTheme.interface(size: 11))
                        .foregroundStyle(showsProblem ? WikiTheme.danger : WikiTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 4)
            }
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel("Description")
                NotesEditor(text: $instructions, placeholder: Self.descriptionPlaceholder, height: 150)
                Text("This becomes the agent’s instructions. It can revise them itself as it learns.")
                    .font(WikiTheme.interface(size: 11))
                    .foregroundStyle(WikiTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error)
                    .font(WikiTheme.interface(size: 11))
                    .foregroundStyle(WikiTheme.danger)
            }
            HStack {
                Spacer()
                Button("Cancel") { completion(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 460)
        .background(WikiTheme.background.ignoresSafeArea())
        .tint(WikiTheme.foreground)
    }

    private var showsProblem: Bool { problem != nil && (nameEdited || !name.isEmpty) }

    private var nameMessage: String {
        if showsProblem, let problem { return problem }
        let safe = AgentRoster.sanitizedName(name)
        if !safe.isEmpty, safe != name.trimmingCharacters(in: .whitespaces) { return "Saved as “\(safe)”." }
        return "Others mention it as @\(safe.isEmpty ? "Name" : safe)."
    }

    private func create() {
        guard problem == nil else { return }
        do {
            let profile = try roster.create(name: name, instructions: instructions, avatar: picture)
            completion(profile)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Get Info

/// Get Info for an agent: its picture, name, tagline and instructions
/// (editable), its memory files, Show in Finder and Delete. It follows the
/// roster live, so an agent editing itself shows up here.
struct AgentInfoSheet: View {
    let roster: AgentRoster
    let agentID: UUID
    /// Opens a memory file (in a tab).
    let openFile: (URL) -> Void
    let dismiss: () -> Void

    @State private var tagline = ""
    @State private var instructions = ""
    /// The values the drafts started from, to tell edits from outside changes.
    @State private var loadedTagline = ""
    @State private var loadedInstructions = ""
    @State private var confirmingDelete = false
    @State private var error: String?

    init(roster: AgentRoster, agentID: UUID, openFile: @escaping (URL) -> Void, dismiss: @escaping () -> Void) {
        self.roster = roster
        self.agentID = agentID
        self.openFile = openFile
        self.dismiss = dismiss
    }

    private var profile: AgentProfile? { roster.agent(id: agentID) }
    private var dirty: Bool { tagline != loadedTagline || instructions != loadedInstructions }

    var body: some View {
        Group {
            if let profile {
                content(profile)
            } else {
                VStack(spacing: 14) {
                    Text("This agent was removed.")
                        .font(WikiTheme.interface(size: 13))
                        .foregroundStyle(WikiTheme.secondary)
                    Button("Done", action: dismiss).keyboardShortcut(.defaultAction)
                }
                .padding(30)
                .frame(width: 480)
            }
        }
        .background(WikiTheme.background.ignoresSafeArea())
        .tint(WikiTheme.foreground)
        .onAppear(perform: sync)
        .onChange(of: profile) { sync() }
    }

    private func content(_ profile: AgentProfile) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 16) {
                PictureWell(image: nil, size: 68, choose: { setAvatar($0) }) {
                    AgentAvatarView(profile: profile, size: 68)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(profile.name)
                        .font(WikiTheme.interface(size: 17, weight: .semibold))
                        .foregroundStyle(WikiTheme.heading)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    TextField("Tagline", text: $tagline, prompt: Text("A one-line role others see"))
                        .textFieldStyle(.roundedBorder)
                        .font(WikiTheme.interface(size: 12))
                        .help("The one line other agents see about this agent’s role. Empty uses the description’s first sentence.")
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel("Instructions")
                NotesEditor(text: $instructions, placeholder: NewAgentSheet.descriptionPlaceholder, height: 150)
            }
            memoriesSection(profile)
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel("Always allowed")
                ScrollView {
                    PermissionRulesList(folder: AgentPermissionStore.key(roster.workspace), agent: profile.id.uuidString)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: 74)
                .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let error {
                Text(error)
                    .font(WikiTheme.interface(size: 11))
                    .foregroundStyle(WikiTheme.danger)
            }
            HStack(spacing: 8) {
                Button("Delete Agent…", role: .destructive) { confirmingDelete = true }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([profile.directory]) }
                Spacer()
                if dirty {
                    Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                    Button("Save") { save(profile) }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: dismiss).keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 480)
        .alert("Delete “\(profile.name)”?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { delete(profile) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its folder, with its instructions and memories, moves to the Trash.")
        }
    }

    private func memoriesSection(_ profile: AgentProfile) -> some View {
        // Memory files change without the profile changing: follow every reload.
        let _ = roster.revision
        let files = roster.memories(of: profile.id)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                FieldLabel("Memories")
                Spacer()
                Text(files.count <= 1 ? "" : "\(files.count - (files.first?.lastPathComponent == "MEMORY.md" ? 1 : 0))")
                    .font(WikiTheme.interface(size: 11))
                    .foregroundStyle(WikiTheme.dim)
            }
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(files, id: \.self) { file in
                        MemoryRow(file: file, directory: profile.directory, open: openFile)
                    }
                    if files.allSatisfy({ $0.lastPathComponent == "MEMORY.md" }) {
                        Text("No memories yet. The agent saves them here as it learns.")
                            .font(WikiTheme.interface(size: 12))
                            .foregroundStyle(WikiTheme.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                }
                .padding(4)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: 132)
            .background(WikiTheme.wash.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WikiTheme.wash.opacity(0.1), lineWidth: 0.5) }
        }
    }

    /// Takes outside changes into fields the user hasn't edited.
    private func sync() {
        guard let profile else { return }
        if tagline == loadedTagline { tagline = profile.tagline }
        if instructions == loadedInstructions { instructions = profile.instructions.trimmingCharacters(in: .newlines) }
        loadedTagline = profile.tagline
        loadedInstructions = profile.instructions.trimmingCharacters(in: .newlines)
    }

    private func save(_ profile: AgentProfile) {
        do {
            try roster.update(profile.id, instructions: instructions != loadedInstructions ? instructions : nil,
                              tagline: tagline != loadedTagline ? tagline : nil, avatar: nil)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func setAvatar(_ image: NSImage) {
        do { try roster.update(agentID, instructions: nil, tagline: nil, avatar: image) }
        catch { self.error = error.localizedDescription }
    }

    private func delete(_ profile: AgentProfile) {
        do {
            try roster.delete(profile.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct MemoryRow: View {
    let file: URL
    let directory: URL
    let open: (URL) -> Void
    @State private var hovering = false

    private var title: String {
        let path = file.standardizedFileURL.path, base = directory.standardizedFileURL.path
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : file.lastPathComponent
    }

    private var modified: Date? {
        try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    var body: some View {
        Button { open(file) } label: {
            HStack(spacing: 8) {
                Image(systemName: title == "MEMORY.md" ? "list.bullet.rectangle" : "doc.text")
                    .font(.system(size: 12))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(WikiTheme.interface(size: 12, weight: title == "MEMORY.md" ? .medium : .regular))
                    .foregroundStyle(WikiTheme.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let modified {
                    Text(modified.formatted(.relative(presentation: .named)))
                        .font(WikiTheme.interface(size: 11))
                        .foregroundStyle(WikiTheme.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovering ? WikiTheme.wash.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(file.path)
    }
}

// MARK: - Picker

/// "Add an agent": the workspace's agents with a checkmark on those in
/// `selected`, then Create New…. Clicking an agent calls `onToggle` (the
/// picker doesn't change `selected` itself); right-click offers Get Info.
struct AgentPickerMenu: View {
    let roster: AgentRoster
    @Binding var selected: Set<UUID>
    let onToggle: (AgentProfile) -> Void
    let onCreate: () -> Void
    let onInfo: (AgentProfile) -> Void

    init(roster: AgentRoster, selected: Binding<Set<UUID>>, onToggle: @escaping (AgentProfile) -> Void,
         onCreate: @escaping () -> Void, onInfo: @escaping (AgentProfile) -> Void) {
        self.roster = roster
        _selected = selected
        self.onToggle = onToggle
        self.onCreate = onCreate
        self.onInfo = onInfo
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if roster.agents.isEmpty {
                emptyState
            } else {
                Text("Add an Agent")
                    .font(WikiTheme.interface(size: 11, weight: .semibold))
                    .foregroundStyle(WikiTheme.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(roster.agents) { profile in
                            PickerRow(selected: selected.contains(profile.id), action: { onToggle(profile) }) {
                                AgentAvatarView(profile: profile, size: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(profile.name)
                                        .font(WikiTheme.interface(size: 13, weight: .medium))
                                        .foregroundStyle(WikiTheme.foreground)
                                        .lineLimit(1)
                                    if !profile.tagline.isEmpty {
                                        Text(profile.tagline)
                                            .font(WikiTheme.interface(size: 11))
                                            .foregroundStyle(WikiTheme.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }
                            }
                            .help(profile.tagline)
                            .contextMenu {
                                Button("Get Info") { onInfo(profile) }
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 300)
                .fixedSize(horizontal: false, vertical: true)
            }
            Rectangle().fill(WikiTheme.hairline).frame(height: 1)
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
            PickerRow(selected: false, action: onCreate) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WikiTheme.secondary)
                    .frame(width: 28, height: 28)
                    .background(WikiTheme.wash.opacity(0.08), in: Circle())
                Text("Create New…")
                    .font(WikiTheme.interface(size: 13))
                    .foregroundStyle(WikiTheme.foreground)
            }
        }
        .padding(6)
        .frame(width: 280)
        // The app's own surface rather than the popover's material, so
        // every theme reads the same (with `hasFullSizeContent`, the arrow too).
        .background(WikiTheme.background.ignoresSafeArea())
        .tint(WikiTheme.foreground)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(WikiTheme.secondary)
            Text("No agents yet")
                .font(WikiTheme.interface(size: 13, weight: .semibold))
                .foregroundStyle(WikiTheme.foreground)
            Text("Agents are named helpers that live in this folder, each with its own role and memory.")
                .font(WikiTheme.interface(size: 11))
                .foregroundStyle(WikiTheme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

private struct PickerRow<Label: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                label()
                Spacer(minLength: 6)
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WikiTheme.foreground)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovering ? WikiTheme.wash.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
